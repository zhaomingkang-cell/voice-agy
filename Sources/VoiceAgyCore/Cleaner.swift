import Foundation

public enum TextCleaner {
    private static let fencedCodeRegex = try! NSRegularExpression(
        pattern: #"(```|~~~)[\s\S]*?\1"#,
        options: [.anchorsMatchLines]
    )
    private static let tableBlockRegex = try! NSRegularExpression(
        pattern: #"(?:^|\n)(?:\|[^\n]*\|\n)(?:\|[\s:|-]+\|\n)(?:\|[^\n]*\|(?:\n|$))*"#,
        options: [.anchorsMatchLines]
    )
    private static let imageRegex = try! NSRegularExpression(pattern: #"!\[[^\]]*\]\([^)]+\)"#)
    private static let linkRegex = try! NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#)
    private static let urlRegex = try! NSRegularExpression(pattern: #"(?:https?|file)://[^\s)>\"]+"#)
    private static let htmlTagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#)
    private static let inlineCodeRegex = try! NSRegularExpression(pattern: #"`([^`\n]+)`"#)
    private static let absPathRegex = try! NSRegularExpression(pattern: #"(?:/[A-Za-z0-9._-]+){3,}"#)
    private static let fullAbsPathRegex = try! NSRegularExpression(pattern: #"^(?:/[A-Za-z0-9._-]+){2,}$"#)
    private static let hrRegex = try! NSRegularExpression(pattern: #"^\s*([-*_])\1{2,}\s*$"#, options: [.anchorsMatchLines])
    private static let headingRegex = try! NSRegularExpression(pattern: #"^\s{0,3}#{1,6}\s+"#, options: [.anchorsMatchLines])
    private static let blockquoteRegex = try! NSRegularExpression(pattern: #"^\s*>\s?(?:\[![A-Z]+\]\s*)?"#, options: [.anchorsMatchLines])
    private static let listMarkerRegex = try! NSRegularExpression(pattern: #"^\s*(?:[-*+]|\d+[.)])\s+"#, options: [.anchorsMatchLines])
    private static let emphasisRegex = try! NSRegularExpression(pattern: #"(\*\*|__|~~|\*|_)"#)
    private static let arrowRegex = try! NSRegularExpression(pattern: #"\s*(?:->|=>|→)\s*"#)
    private static let multiSpaceRegex = try! NSRegularExpression(pattern: #"[ \t]{2,}"#)
    private static let sentenceSplitRegex = try! NSRegularExpression(pattern: #"(?<=[。！？!?；;])\s*"#)
    private static let spokenTagRegex = try! NSRegularExpression(
        pattern: #"(?is)<spoken\b[^>]*>([\s\S]*?)</spoken>"#
    )
    private static let paragraphSplitRegex = try! NSRegularExpression(pattern: #"\n{2,}"#)

    private static let sentenceEndChars: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";"]
    private static let softEndChars: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";", "，", ",", "：", ":"]
    private static let codeOnlyFallback = "已生成代码或内容，请看屏幕。"
    private static let conclusionKeywords = [
        "结论", "总结", "核心", "已完成", "已修复", "修复了", "结果",
        "下一步", "建议", "要点", "tl;dr", "summary", "conclusion",
        "fixed", "done", "result",
    ]

    public static func extractSpokenTag(from text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let withoutCode = replace(fencedCodeRegex, in: text.replacingOccurrences(of: "\r\n", with: "\n"), with: "\n")
        let nsText = withoutCode as NSString
        let matches = spokenTagRegex.matches(
            in: withoutCode,
            range: NSRange(location: 0, length: nsText.length)
        )
        guard let lastMatch = matches.last, lastMatch.numberOfRanges >= 2 else {
            return nil
        }
        let inner = nsText.substring(with: lastMatch.range(at: 1))
        let cleaned = cleanMarkdownForSpeech(
            inner,
            mode: .full,
            maxChars: 0,
            skipCodeOnly: true,
            truncationSuffix: "",
            preferSpokenTag: false
        )
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func extractHeuristicSummary(
        _ text: String,
        maxChars: Int = VoiceConfig.defaultMaxChars,
        suffix: String = VoiceConfig.defaultTruncationSuffix
    ) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }
        let hadCodeOrTable = matches(fencedCodeRegex, in: text) || matches(tableBlockRegex, in: text)

        var normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        normalized = replace(fencedCodeRegex, in: normalized, with: "\n\n")
        normalized = replace(tableBlockRegex, in: normalized, with: "\n\n")
        normalized = replace(imageRegex, in: normalized, with: "")
        normalized = replace(linkRegex, in: normalized, with: "$1")
        normalized = replace(urlRegex, in: normalized, with: "")
        normalized = replace(htmlTagRegex, in: normalized, with: "")
        normalized = simplifyInlineCode(in: normalized)
        normalized = simplifyAbsolutePaths(in: normalized)
        normalized = replace(hrRegex, in: normalized, with: "\n\n")

        let rawParagraphs = splitParagraphs(normalized)
        var cleanedParagraphs: [String] = []
        for rawPara in rawParagraphs {
            var para = rawPara
            para = replace(headingRegex, in: para, with: "")
            para = replace(blockquoteRegex, in: para, with: "")
            para = replace(listMarkerRegex, in: para, with: "")
            para = replace(emphasisRegex, in: para, with: "")
            para = replace(arrowRegex, in: para, with: "，")
            let lines = para
                .components(separatedBy: .newlines)
                .map { replace(multiSpaceRegex, in: $0, with: " ").trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if lines.isEmpty { continue }
            var joinedLines: [String] = []
            for line in lines {
                if let last = joinedLines.last, let lastChar = last.last, !softEndChars.contains(lastChar) {
                    joinedLines[joinedLines.count - 1] = last + "。"
                }
                joinedLines.append(line)
            }
            let block = replace(multiSpaceRegex, in: joinedLines.joined(separator: " "), with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !block.isEmpty {
                cleanedParagraphs.append(block)
            }
        }

        if cleanedParagraphs.isEmpty {
            return hadCodeOrTable ? codeOnlyFallback : ""
        }

        let highSignal = cleanedParagraphs.filter { paragraph in
            let lower = paragraph.lowercased()
            return conclusionKeywords.contains(where: { lower.contains($0) })
        }

        var ordered: [String] = []
        if !highSignal.isEmpty {
            ordered.append(contentsOf: highSignal)
            if let first = cleanedParagraphs.first, !highSignal.contains(first), ordered.joined(separator: " ").count < 40 {
                ordered.append(first)
            }
        } else {
            ordered = cleanedParagraphs
        }

        let combined = ordered
            .map { block -> String in
                if let last = block.last, !softEndChars.contains(last) {
                    return block + "。"
                }
                return block
            }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let effectiveLimit = maxChars > 0 ? min(maxChars, 180) : 180
        return truncateCleanly(combined, maxChars: effectiveLimit, suffix: suffix)
    }

    public static func cleanMarkdownForSpeech(
        _ text: String,
        mode: SpeechMode = .summary,
        maxChars: Int = VoiceConfig.defaultMaxChars,
        skipCodeOnly: Bool = false,
        truncationSuffix: String = VoiceConfig.defaultTruncationSuffix,
        preferSpokenTag: Bool = true
    ) -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }

        if preferSpokenTag, let spoken = extractSpokenTag(from: text) {
            return spoken
        }

        if mode == .aiSummary {
            let summary = extractHeuristicSummary(text, maxChars: maxChars, suffix: truncationSuffix)
            if skipCodeOnly && summary == codeOnlyFallback {
                return ""
            }
            return summary
        }

        let hadCodeOrTable = matches(fencedCodeRegex, in: text) || matches(tableBlockRegex, in: text)

        var cleaned = text.replacingOccurrences(of: "\r\n", with: "\n")
        cleaned = replace(fencedCodeRegex, in: cleaned, with: "\n")
        cleaned = replace(tableBlockRegex, in: cleaned, with: "\n")
        cleaned = replace(imageRegex, in: cleaned, with: "")
        cleaned = replace(linkRegex, in: cleaned, with: "$1")
        cleaned = replace(urlRegex, in: cleaned, with: "")
        cleaned = replace(htmlTagRegex, in: cleaned, with: "")
        cleaned = simplifyInlineCode(in: cleaned)
        cleaned = simplifyAbsolutePaths(in: cleaned)
        cleaned = replace(hrRegex, in: cleaned, with: "")
        cleaned = replace(headingRegex, in: cleaned, with: "")
        cleaned = replace(blockquoteRegex, in: cleaned, with: "")
        cleaned = replace(listMarkerRegex, in: cleaned, with: "")
        cleaned = replace(emphasisRegex, in: cleaned, with: "")
        cleaned = replace(arrowRegex, in: cleaned, with: "，")

        let nonEmptyLines = cleaned
            .components(separatedBy: .newlines)
            .map { replace(multiSpaceRegex, in: $0, with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if nonEmptyLines.isEmpty {
            if hadCodeOrTable && !skipCodeOnly {
                return codeOnlyFallback
            }
            return ""
        }

        var parts: [String] = []
        for line in nonEmptyLines {
            if let last = parts.last, let lastChar = last.last, !softEndChars.contains(lastChar) {
                parts[parts.count - 1] = last + "。"
            }
            parts.append(line)
        }

        let joined = replace(multiSpaceRegex, in: parts.joined(separator: " "), with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        switch mode {
        case .full:
            return joined
        case .lead:
            let limit = maxChars > 0 ? min(maxChars, 160) : 160
            return extractLead(joined, maxChars: limit, suffix: truncationSuffix)
        case .summary, .aiSummary:
            return truncateCleanly(joined, maxChars: maxChars, suffix: truncationSuffix)
        }
    }

    public static func cleanMarkdownForSpeech(_ text: String, config: VoiceConfig) -> String {
        cleanMarkdownForSpeech(
            text,
            mode: config.speechMode,
            maxChars: config.maxChars,
            skipCodeOnly: config.skipCodeOnly,
            truncationSuffix: config.truncationSuffix,
            preferSpokenTag: config.preferSpokenTag
        )
    }

    private static func splitParagraphs(_ text: String) -> [String] {
        let nsText = text as NSString
        let matches = paragraphSplitRegex.matches(
            in: text,
            range: NSRange(location: 0, length: nsText.length)
        )
        var result: [String] = []
        var cursor = 0
        for match in matches {
            let range = NSRange(location: cursor, length: match.range.location - cursor)
            let part = nsText.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty {
                result.append(part)
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < nsText.length {
            let tail = nsText.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                result.append(tail)
            }
        }
        return result
    }

    public static func splitForPipelining(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.count > 45 else { return [trimmed] }

        let sentences = splitSentences(trimmed)
        var rawParts: [String] = sentences.isEmpty ? [trimmed] : sentences

        // Keep the first chunk short so TTS emits the first audio packet rapidly.
        if let first = rawParts.first, first.count > 55 {
            let splitFirst = splitLongFirstClause(first)
            rawParts.removeFirst()
            rawParts.insert(contentsOf: splitFirst, at: 0)
        }

        if rawParts.count <= 1 {
            return rawParts
        }

        var chunks: [String] = [rawParts[0]]
        var buffer = ""
        for part in rawParts.dropFirst() {
            if !buffer.isEmpty && buffer.count + part.count > 140 {
                chunks.append(buffer)
                buffer = part
            } else {
                buffer = buffer.isEmpty ? part : "\(buffer) \(part)"
            }
        }
        if !buffer.isEmpty {
            chunks.append(buffer)
        }
        return chunks
    }

    private static func extractLead(_ text: String, maxChars: Int, suffix: String) -> String {
        let sentences = splitSentences(text)
        if sentences.isEmpty {
            return truncateCleanly(text, maxChars: maxChars, suffix: suffix)
        }

        var selected: [String] = []
        var total = 0
        for sentence in sentences {
            if selected.count >= 2 { break }
            if !selected.isEmpty && total + sentence.count > maxChars { break }
            selected.append(sentence)
            total += sentence.count
            if selected.count == 1 && total >= 36 { break }
        }

        let lead = selected.joined(separator: " ")
        let wasTrimmed = lead.count < text.count
        if lead.count > maxChars {
            return truncateCleanly(lead, maxChars: maxChars, suffix: suffix)
        }
        if wasTrimmed && !suffix.isEmpty {
            let head = stripTrailingPunctuation(lead)
            return "\(head)\(suffix)"
        }
        return lead
    }

    private static func truncateCleanly(_ text: String, maxChars: Int, suffix: String) -> String {
        guard maxChars > 0, text.count > maxChars else { return text }

        let prefix = String(text.prefix(maxChars))
        var bestCutIndex: String.Index?
        for idx in prefix.indices {
            if sentenceEndChars.contains(prefix[idx]) {
                bestCutIndex = idx
            }
        }

        let head: String
        if let cut = bestCutIndex {
            let dist = prefix.distance(from: prefix.startIndex, to: cut)
            if dist >= Int(Double(maxChars) * 0.45) {
                head = stripTrailingPunctuation(String(prefix[...cut]))
            } else {
                head = stripTrailingSoftPunctuation(prefix)
            }
        } else {
            head = stripTrailingSoftPunctuation(prefix)
        }

        if suffix.isEmpty {
            return head
        }
        return "\(head)\(suffix)"
    }

    private static func splitLongFirstClause(_ sentence: String) -> [String] {
        let chars = Array(sentence)
        let upper = min(50, chars.count - 1)
        let clauseMarks: Set<Character> = ["，", "；", ",", ";", "："]
        var cutOffset: Int?
        for i in stride(from: upper, through: min(12, upper), by: -1) {
            if clauseMarks.contains(chars[i]) {
                cutOffset = i
                break
            }
        }
        guard let cut = cutOffset, cut + 1 < chars.count else {
            return [sentence]
        }
        let first = String(chars[...cut]).trimmingCharacters(in: .whitespaces)
        let rest = String(chars[(cut + 1)...]).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? [first] : [first, rest]
    }

    private static func splitSentences(_ text: String) -> [String] {
        let nsText = text as NSString
        let matches = sentenceSplitRegex.matches(
            in: text,
            range: NSRange(location: 0, length: nsText.length)
        )
        var result: [String] = []
        var cursor = 0
        for match in matches {
            let range = NSRange(location: cursor, length: match.range.location - cursor)
            let part = nsText.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty {
                result.append(part)
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < nsText.length {
            let tail = nsText.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                result.append(tail)
            }
        }
        return result
    }

    private static func simplifyInlineCode(in text: String) -> String {
        let nsText = text as NSString
        let matches = inlineCodeRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let inner = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let replacement: String
            if inner.isEmpty {
                replacement = ""
            } else if TextCleaner.matches(fullAbsPathRegex, in: inner) {
                replacement = inner.split(separator: "/").last.map(String.init) ?? inner
            } else if inner.count > 35 && (inner.contains("/") || inner.contains(" ") || inner.contains("--")) {
                replacement = ""
            } else {
                replacement = inner
            }
            result.replaceCharacters(in: match.range, with: replacement)
        }
        return result as String
    }

    private static func simplifyAbsolutePaths(in text: String) -> String {
        let nsText = text as NSString
        let matches = absPathRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let path = nsText.substring(with: match.range)
            let basename = path.split(separator: "/").last.map(String.init) ?? path
            result.replaceCharacters(in: match.range, with: basename)
        }
        return result as String
    }

    private static func stripTrailingPunctuation(_ text: String) -> String {
        let chars = CharacterSet(charactersIn: "。！？.!?;； ")
        return text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: chars)
    }

    private static func stripTrailingSoftPunctuation(_ text: String) -> String {
        let chars = CharacterSet(charactersIn: "，,、:：;；。！？.!? ")
        return text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: chars)
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
