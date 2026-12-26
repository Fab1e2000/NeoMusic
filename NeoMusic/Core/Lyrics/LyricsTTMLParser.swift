import Foundation

extension LyricsDocument {
    /// Parses TTML lyrics (such as AMLL `amll-ttml-db` files) into a `LyricsDocument`.
    /// Preserves word-level timings, inter-span spaces, inline or header translations,
    /// and skips background-vocal / romanization spans so main sung lines stay clean.
    static func parseTTML(_ data: Data, source: String = "AMLL 逐词库") -> Self {
        parseTTMLResult(data, source: source).document
    }

    static func parseTTMLResult(_ data: Data, source: String = "AMLL 逐词库") -> (document: Self, isValidTTML: Bool) {
        guard !data.isEmpty else { return (Self(source: source), false) }
        let delegate = TTMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = delegate
        guard parser.parse(), delegate.sawTTMLRoot else { return (Self(source: source), false) }
        return (delegate.buildDocument(source: source), true)
    }

    static func parseTTML(_ text: String, source: String = "AMLL 逐词库") -> Self {
        guard let data = text.data(using: .utf8) else { return Self(source: source) }
        return parseTTML(data, source: source)
    }
}

private final class TTMLParserDelegate: NSObject, XMLParserDelegate {
    private struct RawLine {
        var key: String?
        var begin: TimeInterval
        var end: TimeInterval?
        var words: [LyricsWord] = []
        var plainText = ""
        var translations: [(lang: String, text: String)] = []
    }

    private struct ActiveWordSpan {
        let begin: TimeInterval
        let end: TimeInterval
        var text: String = ""
    }

    private struct ActiveTranslationSpan {
        let lang: String
        var text: String = ""
    }

    private enum ElementRole {
        case ignored
        case headTranslation(key: String, lang: String)
        case paragraph
        case wordSpan
        case inlineTranslation
        case other
    }

    private var stack: [ElementRole] = []
    private var ignoredDepth = 0
    private var rawLines: [RawLine] = []
    private var currentLine: RawLine?
    private var currentWord: ActiveWordSpan?
    private var currentTranslation: ActiveTranslationSpan?
    private var pendingInterSpanWhitespace = ""
    private var headTranslations: [String: [(lang: String, text: String)]] = [:]
    private var activeHeadTranslation: (key: String, lang: String, text: String)?
    private var headTranslationLang = ""
    private(set) var sawTTMLRoot = false

    private static func localName(_ elementName: String) -> String {
        if let colon = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colon)...]).lowercased()
        }
        return elementName.lowercased()
    }

    private static func attribute(_ attrs: [String: String], localName target: String) -> String? {
        if let exact = attrs[target] { return exact }
        let suffix = ":\(target)"
        for (key, value) in attrs {
            let lowered = key.lowercased()
            if lowered == target || lowered.hasSuffix(suffix) {
                return value
            }
        }
        return nil
    }

    private static func parseTime(_ raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("ms") {
            guard let ms = Double(trimmed.dropLast(2)), ms.isFinite, ms >= 0 else { return nil }
            return ms / 1000
        }
        if trimmed.hasSuffix("s") {
            guard let seconds = Double(trimmed.dropLast()), seconds.isFinite, seconds >= 0 else { return nil }
            return seconds
        }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            guard let seconds = Double(parts[0]), seconds.isFinite, seconds >= 0 else { return nil }
            return seconds
        case 2:
            guard let minutes = Double(parts[0]), minutes.isFinite, minutes >= 0,
                  let seconds = Double(parts[1]), seconds.isFinite, seconds >= 0 else { return nil }
            return minutes * 60 + seconds
        case 3:
            guard let hours = Double(parts[0]), hours.isFinite, hours >= 0,
                  let minutes = Double(parts[1]), minutes.isFinite, minutes >= 0,
                  let seconds = Double(parts[2]), seconds.isFinite, seconds >= 0 else { return nil }
            return hours * 3600 + minutes * 60 + seconds
        default:
            return nil
        }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = Self.localName(elementName)
        if stack.isEmpty, name == "tt" {
            sawTTMLRoot = true
        }
        if ignoredDepth > 0 {
            ignoredDepth += 1
            stack.append(.ignored)
            return
        }

        if name == "translations" || name == "translation" {
            if name == "translation", let lang = Self.attribute(attributeDict, localName: "lang") {
                headTranslationLang = lang
            }
            stack.append(.other)
            return
        }

        if name == "text", currentLine == nil, let key = Self.attribute(attributeDict, localName: "for") {
            let lang = Self.attribute(attributeDict, localName: "lang") ?? headTranslationLang
            activeHeadTranslation = (key, lang, "")
            stack.append(.headTranslation(key: key, lang: lang))
            return
        }

        if name == "p" {
            let role = Self.attribute(attributeDict, localName: "role")?.lowercased()
            if role == "x-bg" || role == "x-roman" {
                ignoredDepth = 1
                stack.append(.ignored)
                return
            }
            let begin = Self.parseTime(Self.attribute(attributeDict, localName: "begin"))
            let end = Self.parseTime(Self.attribute(attributeDict, localName: "end"))
            let key = Self.attribute(attributeDict, localName: "key")
            currentLine = RawLine(key: key, begin: begin ?? -1, end: end)
            pendingInterSpanWhitespace = ""
            stack.append(.paragraph)
            return
        }

        if name == "span", currentLine != nil {
            let role = Self.attribute(attributeDict, localName: "role")?.lowercased()
            let ruby = Self.attribute(attributeDict, localName: "ruby")?.lowercased()
            if role == "x-bg" || role == "x-roman" || ruby == "text" || ruby == "textcontainer" {
                ignoredDepth = 1
                stack.append(.ignored)
                return
            }
            if role == "x-translation" {
                let lang = Self.attribute(attributeDict, localName: "lang") ?? ""
                currentTranslation = ActiveTranslationSpan(lang: lang)
                stack.append(.inlineTranslation)
                return
            }
            if currentWord == nil,
               let begin = Self.parseTime(Self.attribute(attributeDict, localName: "begin")) {
                let end = Self.parseTime(Self.attribute(attributeDict, localName: "end")) ?? begin
                currentWord = ActiveWordSpan(begin: begin, end: end)
                stack.append(.wordSpan)
                return
            }
        }

        stack.append(.other)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard ignoredDepth == 0 else { return }
        if activeHeadTranslation != nil {
            activeHeadTranslation?.text += string
            return
        }
        if currentTranslation != nil {
            currentTranslation?.text += string
            return
        }
        if currentWord != nil {
            currentWord?.text += string
            return
        }
        if currentLine != nil {
            let normalized = string.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            if currentLine?.words.isEmpty == false || !pendingInterSpanWhitespace.isEmpty {
                pendingInterSpanWhitespace += normalized
            } else if currentLine?.plainText.isEmpty == false || !normalized.trimmingCharacters(in: .whitespaces).isEmpty {
                currentLine?.plainText.append(normalized)
            }
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard let role = stack.popLast() else { return }
        switch role {
        case .ignored:
            ignoredDepth = max(0, ignoredDepth - 1)
        case .headTranslation:
            if let entry = activeHeadTranslation {
                let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    headTranslations[entry.key, default: []].append((entry.lang, trimmed))
                }
            }
            activeHeadTranslation = nil
        case .inlineTranslation:
            if let span = currentTranslation {
                let trimmed = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    currentLine?.translations.append((span.lang, trimmed))
                }
            }
            currentTranslation = nil
        case .wordSpan:
            if let word = currentWord, currentLine != nil {
                var text = word.text
                if !pendingInterSpanWhitespace.isEmpty {
                    let glue = collapseSpaces(pendingInterSpanWhitespace)
                    if !glue.isEmpty, currentLine?.words.isEmpty == false {
                        text = glue + text
                    }
                    pendingInterSpanWhitespace = ""
                }
                if !text.isEmpty {
                    let start = max(0, word.begin)
                    let end = max(start, word.end)
                    if let prefix = currentLine?.plainText, !prefix.isEmpty {
                        text = prefix + text
                        currentLine?.plainText.removeAll()
                    }
                    currentLine?.words.append(LyricsWord(text: text, start: start, end: end))
                }
            }
            currentWord = nil
        case .paragraph:
            if var line = currentLine {
                let trailingGlue = collapseSpaces(pendingInterSpanWhitespace)
                    .trimmingCharacters(in: .whitespaces)
                if !trailingGlue.isEmpty, !line.words.isEmpty {
                    let last = line.words[line.words.count - 1]
                    line.words[line.words.count - 1] = LyricsWord(
                        text: last.text + trailingGlue,
                        start: last.start,
                        end: last.end
                    )
                }
                pendingInterSpanWhitespace = ""
                if line.begin < 0, let firstStart = line.words.first?.start {
                    line.begin = firstStart
                }
                if line.begin >= 0 {
                    rawLines.append(line)
                }
            }
            currentLine = nil
        case .other:
            break
        }
    }

    private func collapseSpaces(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        if raw.allSatisfy(\.isWhitespace) { return " " }
        return raw
    }

    private static func preferredTranslation(from candidates: [(lang: String, text: String)]) -> String {
        guard !candidates.isEmpty else { return "" }
        if let zhHans = candidates.first(where: {
            let l = $0.lang.lowercased()
            return l == "zh-cn" || l == "zh-hans" || l == "zh"
        }) {
            return zhHans.text
        }
        if let zh = candidates.first(where: { $0.lang.lowercased().hasPrefix("zh") }) {
            return zh.text
        }
        return candidates[0].text
    }

    private static func repairWords(_ raw: [LyricsWord], lineEnd: TimeInterval?) -> [LyricsWord] {
        var repaired: [LyricsWord] = []
        repaired.reserveCapacity(raw.count)
        for index in raw.indices {
            var start = max(0, raw[index].start)
            var end = max(start, raw[index].end)
            let text = raw[index].text
            guard !text.isEmpty else { continue }

            if let prev = repaired.last {
                if start < prev.start - 0.05 { return [] }
                if start < prev.start { start = prev.start }
            }

            if end <= start {
                let isGlue = text.allSatisfy { $0.isWhitespace || $0.isPunctuation }
                if isGlue, !repaired.isEmpty {
                    let last = repaired[repaired.count - 1]
                    repaired[repaired.count - 1] = LyricsWord(text: last.text + text, start: last.start, end: last.end)
                    continue
                }
                let nextStart = index + 1 < raw.count ? raw[index + 1].start : nil
                if let nextStart, nextStart > start {
                    end = min(nextStart, start + 0.35)
                } else if let lineEnd, lineEnd > start {
                    end = lineEnd
                } else {
                    end = start + 0.25
                }
            }

            if let prev = repaired.last, prev.end > start {
                if start > prev.start {
                    repaired[repaired.count - 1] = LyricsWord(text: prev.text, start: prev.start, end: start)
                } else {
                    let combinedEnd = max(prev.end, end)
                    if combinedEnd >= prev.start + 0.002 {
                        let mid = prev.start + max(0.001, (combinedEnd - prev.start) / 2)
                        repaired[repaired.count - 1] = LyricsWord(text: prev.text, start: prev.start, end: mid)
                        start = mid
                        end = max(mid + 0.001, combinedEnd)
                    } else {
                        repaired[repaired.count - 1] = LyricsWord(
                            text: prev.text + text,
                            start: prev.start,
                            end: max(prev.start + 0.001, combinedEnd)
                        )
                        continue
                    }
                }
            }

            guard end > start else { continue }
            repaired.append(LyricsWord(text: text, start: start, end: end))
        }

        // Trim boundary whitespace so words.map(\.text).joined() stays clean.
        if !repaired.isEmpty {
            let first = repaired[0]
            let trimmed = first.text.replacingOccurrences(of: #"^[ \t]+"#, with: "", options: .regularExpression)
            if trimmed != first.text {
                if trimmed.isEmpty { repaired.removeFirst() }
                else { repaired[0] = LyricsWord(text: trimmed, start: first.start, end: first.end) }
            }
        }
        if !repaired.isEmpty {
            let last = repaired[repaired.count - 1]
            let trimmed = last.text.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
            if trimmed != last.text {
                if trimmed.isEmpty { repaired.removeLast() }
                else { repaired[repaired.count - 1] = LyricsWord(text: trimmed, start: last.start, end: last.end) }
            }
        }
        return repaired
    }

    func buildDocument(source: String) -> LyricsDocument {
        let sorted = rawLines.enumerated().sorted { lhs, rhs in
            lhs.element.begin == rhs.element.begin
                ? lhs.offset < rhs.offset
                : lhs.element.begin < rhs.element.begin
        }.map(\.element)

        var lines: [LyricsLine] = []
        lines.reserveCapacity(sorted.count)
        var previousEnd: TimeInterval?

        for raw in sorted {
            let words = Self.repairWords(raw.words, lineEnd: raw.end)
            let text: String
            if !words.isEmpty {
                text = words.map(\.text).joined()
            } else {
                let fallbackText = raw.plainText + raw.words.map(\.text).joined()
                text = fallbackText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !text.isEmpty else { continue }

            let lineStart = words.first?.start ?? raw.begin
            // Emit an instrumental cue when TTML leaves a >4s interlude between sung lines.
            if let previousEnd, lineStart - previousEnd > 4.0 {
                lines.append(LyricsLine(id: lines.count, time: previousEnd, text: ""))
            }

            var translationCandidates = raw.translations
            if let key = raw.key, let fromHead = headTranslations[key] {
                translationCandidates.append(contentsOf: fromHead)
            }
            let translation = Self.preferredTranslation(from: translationCandidates)

            lines.append(LyricsLine(
                id: lines.count,
                time: lineStart,
                text: text,
                translation: translation,
                words: words
            ))
            let resolvedEnd = max(raw.end ?? 0, words.last?.end ?? lineStart)
            previousEnd = max(previousEnd ?? resolvedEnd, resolvedEnd)
        }

        let plainText = lines.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
        return LyricsDocument(lines: lines, plainText: plainText, source: source)
    }
}
