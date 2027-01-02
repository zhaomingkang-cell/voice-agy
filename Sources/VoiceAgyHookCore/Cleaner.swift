import Foundation

public struct SpeechAnalysisResult: Equatable, Sendable {
    public let cleanedText: String
    public let hasExplicitSpokenTag: Bool

    public init(cleanedText: String, hasExplicitSpokenTag: Bool) {
        self.cleanedText = cleanedText
        self.hasExplicitSpokenTag = hasExplicitSpokenTag
    }
}

public enum TextCleaner {
    private static let sentenceEndChars: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";"]
    private static let softEndChars: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";", "，", ",", "：", ":"]
    private static let codeOnlyFallback = "已生成代码或内容，请看屏幕。"
    private static let conclusionKeywords = [
        "结论", "总结", "核心", "已完成", "已修复", "修复了", "结果",
        "下一步", "建议", "要点", "tl;dr", "summary", "conclusion",
        "fixed", "done", "result",
    ]

    public static func analyzeForSpeech(_ text: String, config: VoiceConfig) -> SpeechAnalysisResult {
        analyzeForSpeech(
            text,
            mode: config.speechMode,
            maxChars: config.maxChars,
            skipCodeOnly: config.skipCodeOnly,
            truncationSuffix: config.truncationSuffix,
            preferSpokenTag: config.preferSpokenTag
        )
    }

    public static func analyzeForSpeech(
        _ text: String,
        mode: SpeechMode = .summary,
        maxChars: Int = VoiceConfig.defaultMaxChars,
        skipCodeOnly: Bool = false,
        truncationSuffix: String = VoiceConfig.defaultTruncationSuffix,
        preferSpokenTag: Bool = true
    ) -> SpeechAnalysisResult {
        guard !text.isEmpty, containsNonWhitespace(text) else {
            return SpeechAnalysisResult(cleanedText: "", hasExplicitSpokenTag: false)
        }

        let parsed = parseUTF8(text, scanSpokenTag: preferSpokenTag)

        if preferSpokenTag, let spokenInner = parsed.lastSpokenInner {
            let spokenCleaned = cleanMarkdownForSpeech(
                spokenInner,
                mode: .full,
                maxChars: 0,
                skipCodeOnly: true,
                truncationSuffix: "",
                preferSpokenTag: false
            )
            if !spokenCleaned.isEmpty {
                return SpeechAnalysisResult(cleanedText: spokenCleaned, hasExplicitSpokenTag: true)
            }
        }

        if mode == .aiSummary {
            let summary = buildHeuristicSummary(
                paragraphs: parsed.paragraphs,
                hadCodeOrTable: parsed.hadCodeOrTable,
                maxChars: maxChars,
                suffix: truncationSuffix
            )
            if skipCodeOnly && summary == codeOnlyFallback {
                return SpeechAnalysisResult(cleanedText: "", hasExplicitSpokenTag: false)
            }
            return SpeechAnalysisResult(cleanedText: summary, hasExplicitSpokenTag: false)
        }

        if parsed.paragraphs.isEmpty {
            if parsed.hadCodeOrTable && !skipCodeOnly {
                return SpeechAnalysisResult(cleanedText: codeOnlyFallback, hasExplicitSpokenTag: false)
            }
            return SpeechAnalysisResult(cleanedText: "", hasExplicitSpokenTag: false)
        }

        let joined = joinBlocks(parsed.paragraphs)
        let result: String
        switch mode {
        case .full:
            result = joined
        case .lead:
            let limit = maxChars > 0 ? min(maxChars, 160) : 160
            result = extractLead(joined, maxChars: limit, suffix: truncationSuffix)
        case .summary, .aiSummary:
            result = truncateCleanly(joined, maxChars: maxChars, suffix: truncationSuffix)
        }
        return SpeechAnalysisResult(cleanedText: result, hasExplicitSpokenTag: false)
    }

    public static func extractSpokenTag(from text: String) -> String? {
        guard !text.isEmpty else { return nil }
        let inner: String? = withUTF8Buffer(text) { buf in
            findLastSpokenTagInner(in: buf)
        }
        guard let inner else { return nil }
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
        guard !text.isEmpty, containsNonWhitespace(text) else {
            return ""
        }
        let parsed = parseUTF8(text, scanSpokenTag: false)
        return buildHeuristicSummary(
            paragraphs: parsed.paragraphs,
            hadCodeOrTable: parsed.hadCodeOrTable,
            maxChars: maxChars,
            suffix: suffix
        )
    }

    public static func cleanMarkdownForSpeech(
        _ text: String,
        mode: SpeechMode = .summary,
        maxChars: Int = VoiceConfig.defaultMaxChars,
        skipCodeOnly: Bool = false,
        truncationSuffix: String = VoiceConfig.defaultTruncationSuffix,
        preferSpokenTag: Bool = true
    ) -> String {
        analyzeForSpeech(
            text,
            mode: mode,
            maxChars: maxChars,
            skipCodeOnly: skipCodeOnly,
            truncationSuffix: truncationSuffix,
            preferSpokenTag: preferSpokenTag
        ).cleanedText
    }

    public static func cleanMarkdownForSpeech(_ text: String, config: VoiceConfig) -> String {
        analyzeForSpeech(text, config: config).cleanedText
    }

    public static func splitForPipelining(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.count > 45 else { return [trimmed] }

        let sentences = splitSentences(trimmed)
        var rawParts: [String] = sentences.isEmpty ? [trimmed] : sentences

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

    /// Splits very long text on sentence boundaries into bounded segments for gapless sequential streaming.
    public static func splitForStreamingSegments(_ text: String, maxSegmentChars: Int = 1200) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard trimmed.count > maxSegmentChars else { return [trimmed] }

        let sentences = splitSentences(trimmed)
        guard !sentences.isEmpty else { return [trimmed] }

        var segments: [String] = []
        var buffer = ""
        for sentence in sentences {
            if !buffer.isEmpty && buffer.count + 1 + sentence.count > maxSegmentChars {
                segments.append(buffer)
                buffer = sentence
            } else {
                buffer = buffer.isEmpty ? sentence : "\(buffer) \(sentence)"
            }
        }
        if !buffer.isEmpty {
            segments.append(buffer)
        }
        return segments
    }

    // MARK: - Summary & Truncation Helpers

    private static let conclusionKeywordBytes: [[UInt8]] = conclusionKeywords.map { Array($0.utf8) }

    private static func containsConclusionKeyword(_ paragraph: String) -> Bool {
        withUTF8Buffer(paragraph) { buf in
            let n = buf.count
            for kw in conclusionKeywordBytes {
                let m = kw.count
                if m > n { continue }
                let first = kw[0]
                var i = 0
                let limit = n - m
                while i <= limit {
                    var b = buf[i]
                    if b >= 0x41 && b <= 0x5A { b += 0x20 }
                    if b == first {
                        var matched = true
                        var k = 1
                        while k < m {
                            var cb = buf[i + k]
                            if cb >= 0x41 && cb <= 0x5A { cb += 0x20 }
                            if cb != kw[k] {
                                matched = false
                                break
                            }
                            k += 1
                        }
                        if matched { return true }
                    }
                    i += 1
                }
            }
            return false
        }
    }

    private static func buildHeuristicSummary(
        paragraphs: [String],
        hadCodeOrTable: Bool,
        maxChars: Int,
        suffix: String
    ) -> String {
        if paragraphs.isEmpty {
            return hadCodeOrTable ? codeOnlyFallback : ""
        }

        let highSignal = paragraphs.filter { containsConclusionKeyword($0) }

        var ordered: [String]
        if !highSignal.isEmpty {
            ordered = highSignal
            if let first = paragraphs.first,
               !highSignal.contains(first),
               ordered.joined(separator: " ").count < 40 {
                ordered.append(first)
            }
        } else {
            ordered = paragraphs
        }

        let combined = joinBlocks(ordered)
        let effectiveLimit = maxChars > 0 ? min(maxChars, 180) : 180
        return truncateCleanly(combined, maxChars: effectiveLimit, suffix: suffix)
    }

    private static func joinBlocks(_ blocks: [String]) -> String {
        guard !blocks.isEmpty else { return "" }
        if blocks.count == 1 { return blocks[0] }
        var out = ""
        out.reserveCapacity(blocks.reduce(0) { $0 + $1.count + 2 })
        for (idx, block) in blocks.enumerated() {
            if idx > 0 {
                if let last = out.last, !softEndChars.contains(last) {
                    out.append("。")
                }
                out.append(" ")
            }
            out.append(block)
        }
        return out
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
        var result: [String] = []
        var start = text.startIndex
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch == "。" || ch == "！" || ch == "？" || ch == "!" || ch == "?" || ch == "；" || ch == ";" {
                let next = text.index(after: i)
                let slice = text[start..<next].trimmingCharacters(in: .whitespacesAndNewlines)
                if !slice.isEmpty {
                    result.append(slice)
                }
                var cursor = next
                while cursor < text.endIndex && text[cursor].isWhitespace {
                    cursor = text.index(after: cursor)
                }
                start = cursor
                i = cursor
                continue
            }
            i = text.index(after: i)
        }
        if start < text.endIndex {
            let tail = text[start...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                result.append(tail)
            }
        }
        return result
    }

    private static func stripTrailingPunctuation(_ text: String) -> String {
        let chars = CharacterSet(charactersIn: "。！？.!?;； ")
        return text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: chars)
    }

    private static func stripTrailingSoftPunctuation(_ text: String) -> String {
        let chars = CharacterSet(charactersIn: "，,、:：;；。！？.!? ")
        return text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: chars)
    }

    @inline(__always)
    private static func containsNonWhitespace(_ text: String) -> Bool {
        withUTF8Buffer(text) { buf in
            for i in 0..<buf.count {
                let b = buf[i]
                if b != 0x20 && b != 0x09 && b != 0x0A && b != 0x0D {
                    if b < 0x80 { return true }
                    return text.contains(where: { !$0.isWhitespace })
                }
            }
            return false
        }
    }

    // MARK: - Single-Pass UTF-8 State Machine

    private struct ParsedDocument {
        let paragraphs: [String]
        let hadCodeOrTable: Bool
        let lastSpokenInner: String?
    }

    private static let openSpokenBytes: [UInt8] = Array("<spoken".utf8)
    private static let closeSpokenBytes: [UInt8] = Array("</spoken>".utf8)
    private static let httpBytes: [UInt8] = Array("http://".utf8)
    private static let httpsBytes: [UInt8] = Array("https://".utf8)
    private static let fileBytes: [UInt8] = Array("file://".utf8)
    private static let chineseCommaUTF8: [UInt8] = [0xEF, 0xBC, 0x8C] // '，'
    private static let chinesePeriodUTF8: [UInt8] = [0xE3, 0x80, 0x82] // '。'

    @inline(__always)
    private static func withUTF8Buffer<T>(_ text: String, _ body: (UnsafeBufferPointer<UInt8>) -> T) -> T {
        if let result = text.utf8.withContiguousStorageIfAvailable(body) {
            return result
        }
        let copy = ContiguousArray(text.utf8)
        return copy.withUnsafeBufferPointer(body)
    }

    private static func findLastSpokenTagInner(in buf: UnsafeBufferPointer<UInt8>) -> String? {
        let n = buf.count
        var i = 0
        var fenceChar: UInt8 = 0
        var fenceLen = 0
        var inSpoken = false
        var spokenStart = 0
        var lastInner: (Int, Int)?

        while i < n {
            var lineEnd = i
            while lineEnd < n && buf[lineEnd] != 0x0A { lineEnd += 1 }
            var trimmedEnd = lineEnd
            if trimmedEnd > i && buf[trimmedEnd - 1] == 0x0D { trimmedEnd -= 1 }

            if fenceChar != 0 {
                if isClosingFence(buf, start: i, end: trimmedEnd, fenceChar: fenceChar, minLen: fenceLen) {
                    fenceChar = 0
                    fenceLen = 0
                }
            } else if let (fc, fl) = matchOpeningFence(buf, start: i, end: trimmedEnd) {
                fenceChar = fc
                fenceLen = fl
            } else {
                var p = i
                while p < trimmedEnd {
                    if !inSpoken {
                        if buf[p] == 0x3C, let innerStart = matchSpokenOpenTag(buf, at: p, limit: n) {
                            inSpoken = true
                            spokenStart = innerStart
                            p = min(innerStart, trimmedEnd)
                            continue
                        }
                    } else {
                        if p < spokenStart {
                            p = min(spokenStart, trimmedEnd)
                            continue
                        }
                        if buf[p] == 0x3C, matchASCIIPrefixCaseInsensitive(buf, at: p, limit: n, needle: closeSpokenBytes) {
                            lastInner = (spokenStart, p)
                            inSpoken = false
                            p += closeSpokenBytes.count
                            continue
                        }
                    }
                    p += 1
                }
            }
            i = lineEnd < n ? lineEnd + 1 : n
        }

        guard let (s, e) = lastInner, e > s else { return nil }
        return String(decoding: UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: s), count: e - s), as: UTF8.self)
    }

    private static func parseUTF8(_ text: String, scanSpokenTag: Bool) -> ParsedDocument {
        withUTF8Buffer(text) { buf in
            let n = buf.count
            var paragraphs: [String] = []
            var currentParaBytes: [UInt8] = []
            var lineBuf: [UInt8] = []
            lineBuf.reserveCapacity(256)
            currentParaBytes.reserveCapacity(min(512, n))

            var hadCodeOrTable = false
            var fenceChar: UInt8 = 0
            var fenceLen = 0

            var inSpoken = false
            var spokenStart = 0
            var lastSpokenRange: (Int, Int)?

            func flushParagraph() {
                guard !currentParaBytes.isEmpty else { return }
                var s = 0
                var e = currentParaBytes.count
                while e > s && (currentParaBytes[e - 1] == 0x20 || currentParaBytes[e - 1] == 0x09 || currentParaBytes[e - 1] == 0x0A || currentParaBytes[e - 1] == 0x0D) { e -= 1 }
                while s < e && (currentParaBytes[s] == 0x20 || currentParaBytes[s] == 0x09 || currentParaBytes[s] == 0x0A || currentParaBytes[s] == 0x0D) { s += 1 }
                if e > s {
                    let str = currentParaBytes.withUnsafeBufferPointer { ptr in
                        String(decoding: UnsafeBufferPointer(start: ptr.baseAddress!.advanced(by: s), count: e - s), as: UTF8.self)
                    }
                    paragraphs.append(str)
                }
                currentParaBytes.removeAll(keepingCapacity: true)
            }

            func appendLineToParagraph(_ bytes: [UInt8]) {
                guard !bytes.isEmpty else { return }
                if !currentParaBytes.isEmpty {
                    if !endsWithSoftPunctuation(currentParaBytes) {
                        currentParaBytes.append(contentsOf: chinesePeriodUTF8)
                    }
                    currentParaBytes.append(0x20)
                }
                currentParaBytes.append(contentsOf: bytes)
            }

            var i = 0
            while i < n {
                var lineEnd = i
                while lineEnd < n && buf[lineEnd] != 0x0A { lineEnd += 1 }
                var trimmedEnd = lineEnd
                if trimmedEnd > i && buf[trimmedEnd - 1] == 0x0D { trimmedEnd -= 1 }
                let nextLineStart = lineEnd < n ? lineEnd + 1 : n

                // 1. Inside fenced code block
                if fenceChar != 0 {
                    if isClosingFence(buf, start: i, end: trimmedEnd, fenceChar: fenceChar, minLen: fenceLen) {
                        fenceChar = 0
                        fenceLen = 0
                    }
                    i = nextLineStart
                    continue
                }

                // 2. Opening fenced code block
                if let (fc, fl) = matchOpeningFence(buf, start: i, end: trimmedEnd) {
                    fenceChar = fc
                    fenceLen = fl
                    hadCodeOrTable = true
                    flushParagraph()
                    i = nextLineStart
                    continue
                }

                // 3. Track <spoken>...</spoken> outside code fences in the same pass
                if scanSpokenTag {
                    var p = i
                    while p < trimmedEnd {
                        if !inSpoken {
                            if buf[p] == 0x3C, let innerStart = matchSpokenOpenTag(buf, at: p, limit: n) {
                                inSpoken = true
                                spokenStart = innerStart
                                p = min(innerStart, trimmedEnd)
                                continue
                            }
                        } else {
                            if buf[p] == 0x3C, matchASCIIPrefixCaseInsensitive(buf, at: p, limit: n, needle: closeSpokenBytes) {
                                lastSpokenRange = (spokenStart, p)
                                inSpoken = false
                                p += closeSpokenBytes.count
                                continue
                            }
                        }
                        p += 1
                    }
                }

                // 4. Empty / whitespace-only line breaks paragraph
                if isAllHorizontalWhitespace(buf, start: i, end: trimmedEnd) {
                    flushParagraph()
                    i = nextLineStart
                    continue
                }

                // 5. Markdown table block: header line + separator line + contiguous |...| rows
                if isTableRow(buf, start: i, end: trimmedEnd), nextLineStart < n {
                    var sepEnd = nextLineStart
                    while sepEnd < n && buf[sepEnd] != 0x0A { sepEnd += 1 }
                    let sepTrimmedEnd = (sepEnd > nextLineStart && buf[sepEnd - 1] == 0x0D) ? sepEnd - 1 : sepEnd
                    if isTableSeparatorRow(buf, start: nextLineStart, end: sepTrimmedEnd) {
                        hadCodeOrTable = true
                        flushParagraph()
                        var rowStart = sepEnd < n ? sepEnd + 1 : n
                        while rowStart < n {
                            var rowEnd = rowStart
                            while rowEnd < n && buf[rowEnd] != 0x0A { rowEnd += 1 }
                            let rowTrimmedEnd = (rowEnd > rowStart && buf[rowEnd - 1] == 0x0D) ? rowEnd - 1 : rowEnd
                            if isTableRow(buf, start: rowStart, end: rowTrimmedEnd) {
                                rowStart = rowEnd < n ? rowEnd + 1 : n
                            } else {
                                break
                            }
                        }
                        i = rowStart
                        continue
                    }
                }

                // 6. Horizontal rule (---, ***, ___)
                if isHorizontalRule(buf, start: i, end: trimmedEnd) {
                    flushParagraph()
                    i = nextLineStart
                    continue
                }

                // 7. Strip line-start markdown prefixes (heading, blockquote, list marker)
                var contentStart = skipLinePrefixes(buf, start: i, end: trimmedEnd)

                // Skip trailing horizontal whitespace
                var contentEnd = trimmedEnd
                while contentEnd > contentStart && (buf[contentEnd - 1] == 0x20 || buf[contentEnd - 1] == 0x09) {
                    contentEnd -= 1
                }
                while contentStart < contentEnd && (buf[contentStart] == 0x20 || buf[contentStart] == 0x09) {
                    contentStart += 1
                }

                if contentStart < contentEnd {
                    lineBuf.removeAll(keepingCapacity: true)
                    cleanInlineBytes(buf, start: contentStart, end: contentEnd, into: &lineBuf)
                    // Trim trailing/leading spaces left by stripped inline tokens
                    while let last = lineBuf.last, last == 0x20 { lineBuf.removeLast() }
                    if let firstNonSpace = lineBuf.firstIndex(where: { $0 != 0x20 }) {
                        if firstNonSpace > 0 {
                            lineBuf.removeFirst(firstNonSpace)
                        }
                        appendLineToParagraph(lineBuf)
                    }
                }

                i = nextLineStart
            }

            flushParagraph()

            var lastSpokenInner: String?
            if let (s, e) = lastSpokenRange, e > s {
                lastSpokenInner = String(
                    decoding: UnsafeBufferPointer(start: buf.baseAddress!.advanced(by: s), count: e - s),
                    as: UTF8.self
                )
            }
            return ParsedDocument(
                paragraphs: paragraphs,
                hadCodeOrTable: hadCodeOrTable,
                lastSpokenInner: lastSpokenInner
            )
        }
    }

    @inline(__always)
    private static func isAllHorizontalWhitespace(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        var i = start
        while i < end {
            let b = buf[i]
            if b != 0x20 && b != 0x09 { return false }
            i += 1
        }
        return true
    }

    private static func matchOpeningFence(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> (UInt8, Int)? {
        var i = start
        while i < end && (buf[i] == 0x20 || buf[i] == 0x09) { i += 1 }
        guard i + 2 < end else { return nil }
        let ch = buf[i]
        guard ch == 0x60 || ch == 0x7E else { return nil } // '`' or '~'
        var count = 0
        while i < end && buf[i] == ch {
            count += 1
            i += 1
        }
        guard count >= 3 else { return nil }
        return (ch, count)
    }

    private static func isClosingFence(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        fenceChar: UInt8,
        minLen: Int
    ) -> Bool {
        var i = start
        while i < end && (buf[i] == 0x20 || buf[i] == 0x09) { i += 1 }
        var count = 0
        while i < end && buf[i] == fenceChar {
            count += 1
            i += 1
        }
        guard count >= minLen else { return false }
        return isAllHorizontalWhitespace(buf, start: i, end: end)
    }

    private static func isTableRow(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        var s = start
        var e = end
        while s < e && (buf[s] == 0x20 || buf[s] == 0x09) { s += 1 }
        while e > s && (buf[e - 1] == 0x20 || buf[e - 1] == 0x09) { e -= 1 }
        guard e - s >= 2 else { return false }
        return buf[s] == 0x7C && buf[e - 1] == 0x7C // '|'
    }

    private static func isTableSeparatorRow(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        var s = start
        var e = end
        while s < e && (buf[s] == 0x20 || buf[s] == 0x09) { s += 1 }
        while e > s && (buf[e - 1] == 0x20 || buf[e - 1] == 0x09) { e -= 1 }
        guard e - s >= 3, buf[s] == 0x7C, buf[e - 1] == 0x7C else { return false }
        var sawDash = false
        var i = s + 1
        while i < e - 1 {
            let b = buf[i]
            if b == 0x2D { sawDash = true } // '-'
            else if b != 0x7C && b != 0x3A && b != 0x20 && b != 0x09 { return false }
            i += 1
        }
        return sawDash
    }

    private static func isHorizontalRule(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        var s = start
        var e = end
        while s < e && (buf[s] == 0x20 || buf[s] == 0x09) { s += 1 }
        while e > s && (buf[e - 1] == 0x20 || buf[e - 1] == 0x09) { e -= 1 }
        guard e - s >= 3 else { return false }
        let ch = buf[s]
        guard ch == 0x2D || ch == 0x2A || ch == 0x5F else { return false } // '-', '*', '_'
        for i in (s + 1)..<e where buf[i] != ch {
            return false
        }
        return true
    }

    private static func skipLinePrefixes(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int {
        var i = start
        // Heading: 0..3 spaces + 1..6 '#' + space/tab
        var spaces = 0
        while i + spaces < end && buf[i + spaces] == 0x20 && spaces < 3 { spaces += 1 }
        if i + spaces < end && buf[i + spaces] == 0x23 {
            var h = i + spaces
            var hashes = 0
            while h < end && buf[h] == 0x23 && hashes < 7 {
                hashes += 1
                h += 1
            }
            if hashes >= 1 && hashes <= 6 && h < end && (buf[h] == 0x20 || buf[h] == 0x09) {
                while h < end && (buf[h] == 0x20 || buf[h] == 0x09) { h += 1 }
                i = h
            }
        }

        // Blockquote: optional spaces + '>' + optional space + optional [!ALERT]
        var bq = i
        while bq < end && (buf[bq] == 0x20 || buf[bq] == 0x09) { bq += 1 }
        if bq < end && buf[bq] == 0x3E { // '>'
            bq += 1
            if bq < end && (buf[bq] == 0x20 || buf[bq] == 0x09) { bq += 1 }
            if bq + 3 < end && buf[bq] == 0x5B && buf[bq + 1] == 0x21 { // '[!'
                var close = bq + 2
                while close < end && buf[close] >= 0x41 && buf[close] <= 0x5A { close += 1 }
                if close > bq + 2 && close < end && buf[close] == 0x5D { // ']'
                    bq = close + 1
                    while bq < end && (buf[bq] == 0x20 || buf[bq] == 0x09) { bq += 1 }
                }
            }
            i = bq
        }

        // List marker: optional spaces + (-/*/+ or \d+[.)]) + space/tab
        var lm = i
        while lm < end && (buf[lm] == 0x20 || buf[lm] == 0x09) { lm += 1 }
        if lm + 1 < end {
            let b = buf[lm]
            if (b == 0x2D || b == 0x2A || b == 0x2B) && (buf[lm + 1] == 0x20 || buf[lm + 1] == 0x09) {
                lm += 2
                while lm < end && (buf[lm] == 0x20 || buf[lm] == 0x09) { lm += 1 }
                i = lm
            } else if b >= 0x30 && b <= 0x39 {
                var d = lm
                while d < end && buf[d] >= 0x30 && buf[d] <= 0x39 { d += 1 }
                if d + 1 < end && (buf[d] == 0x2E || buf[d] == 0x29) && (buf[d + 1] == 0x20 || buf[d + 1] == 0x09) {
                    d += 2
                    while d < end && (buf[d] == 0x20 || buf[d] == 0x09) { d += 1 }
                    i = d
                }
            }
        }

        return i
    }

    private static func cleanInlineBytes(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        into out: inout [UInt8]
    ) {
        @inline(__always)
        func appendSpace() {
            if let last = out.last, last != 0x20 {
                out.append(0x20)
            }
        }

        @inline(__always)
        func popTrailingSpaces() {
            while let last = out.last, last == 0x20 {
                out.removeLast()
            }
        }

        var i = start
        while i < end {
            let b = buf[i]

            // Horizontal whitespace collapse
            if b == 0x20 || b == 0x09 {
                appendSpace()
                i += 1
                while i < end && (buf[i] == 0x20 || buf[i] == 0x09) { i += 1 }
                continue
            }

            // Image ![alt](url) -> drop
            if b == 0x21 && i + 1 < end && buf[i + 1] == 0x5B { // '!['
                if let closeBracket = findByte(0x5D, in: buf, from: i + 2, limit: end),
                   closeBracket + 1 < end,
                   buf[closeBracket + 1] == 0x28,
                   let closeParen = findByte(0x29, in: buf, from: closeBracket + 2, limit: end) {
                    i = closeParen + 1
                    continue
                }
            }

            // Link [label](url) -> keep cleaned label, drop url
            if b == 0x5B { // '['
                if let closeBracket = findByte(0x5D, in: buf, from: i + 1, limit: end),
                   closeBracket + 1 < end,
                   buf[closeBracket + 1] == 0x28,
                   let closeParen = findByte(0x29, in: buf, from: closeBracket + 2, limit: end) {
                    cleanInlineBytes(buf, start: i + 1, end: closeBracket, into: &out)
                    i = closeParen + 1
                    continue
                }
            }

            // URL http://, https://, file://
            if (b == 0x68 || b == 0x66),
               let prefixLen = matchURLScheme(buf, at: i, limit: end) {
                var u = i + prefixLen
                while u < end {
                    let c = buf[u]
                    if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x29 || c == 0x3E || c == 0x22 {
                        break
                    }
                    u += 1
                }
                i = u
                continue
            }

            // HTML tag <...>
            if b == 0x3C, let closeAngle = findByte(0x3E, in: buf, from: i + 1, limit: end), closeAngle > i + 1 {
                i = closeAngle + 1
                continue
            }

            // Inline code `...`
            if b == 0x60, let closeTick = findByte(0x60, in: buf, from: i + 1, limit: end) {
                var innerStart = i + 1
                var innerEnd = closeTick
                while innerStart < innerEnd && (buf[innerStart] == 0x20 || buf[innerStart] == 0x09) { innerStart += 1 }
                while innerEnd > innerStart && (buf[innerEnd - 1] == 0x20 || buf[innerEnd - 1] == 0x09) { innerEnd -= 1 }
                if innerEnd > innerStart {
                    if let basenameRange = fullAbsPathBasenameRange(buf, start: innerStart, end: innerEnd) {
                        for k in basenameRange { out.append(buf[k]) }
                    } else if shouldDropLongInlineCode(buf, start: innerStart, end: innerEnd) {
                        // Dropped (long CLI command or path expression)
                    } else {
                        for k in innerStart..<innerEnd { out.append(buf[k]) }
                    }
                }
                i = closeTick + 1
                continue
            }

            // Absolute path (?:/[A-Za-z0-9._-]+){3,}
            if b == 0x2F, let (pathEnd, lastSlash) = matchAbsPath(buf, at: i, limit: end, minSegments: 3) {
                for k in (lastSlash + 1)..<pathEnd {
                    out.append(buf[k])
                }
                i = pathEnd
                continue
            }

            // Emphasis markers **, __, ~~, *, _
            if b == 0x2A || b == 0x5F {
                i += 1
                continue
            }
            if b == 0x7E && i + 1 < end && buf[i + 1] == 0x7E {
                i += 2
                continue
            }

            // Arrows ->, =>, → (UTF-8 E2 86 92)
            if (b == 0x2D || b == 0x3D) && i + 1 < end && buf[i + 1] == 0x3E {
                popTrailingSpaces()
                out.append(contentsOf: chineseCommaUTF8)
                i += 2
                while i < end && (buf[i] == 0x20 || buf[i] == 0x09) { i += 1 }
                continue
            }
            if b == 0xE2 && i + 2 < end && buf[i + 1] == 0x86 && buf[i + 2] == 0x92 {
                popTrailingSpaces()
                out.append(contentsOf: chineseCommaUTF8)
                i += 3
                while i < end && (buf[i] == 0x20 || buf[i] == 0x09) { i += 1 }
                continue
            }

            out.append(b)
            i += 1
        }
    }

    @inline(__always)
    private static func findByte(_ target: UInt8, in buf: UnsafeBufferPointer<UInt8>, from: Int, limit: Int) -> Int? {
        var i = from
        while i < limit {
            if buf[i] == target { return i }
            i += 1
        }
        return nil
    }

    @inline(__always)
    private static func matchURLScheme(_ buf: UnsafeBufferPointer<UInt8>, at i: Int, limit: Int) -> Int? {
        if matchASCIIPrefix(buf, at: i, limit: limit, needle: httpsBytes) { return httpsBytes.count }
        if matchASCIIPrefix(buf, at: i, limit: limit, needle: httpBytes) { return httpBytes.count }
        if matchASCIIPrefix(buf, at: i, limit: limit, needle: fileBytes) { return fileBytes.count }
        return nil
    }

    @inline(__always)
    private static func matchASCIIPrefix(
        _ buf: UnsafeBufferPointer<UInt8>,
        at i: Int,
        limit: Int,
        needle: [UInt8]
    ) -> Bool {
        guard i + needle.count <= limit else { return false }
        for k in 0..<needle.count {
            if buf[i + k] != needle[k] { return false }
        }
        return true
    }

    @inline(__always)
    private static func matchASCIIPrefixCaseInsensitive(
        _ buf: UnsafeBufferPointer<UInt8>,
        at i: Int,
        limit: Int,
        needle: [UInt8]
    ) -> Bool {
        guard i + needle.count <= limit else { return false }
        for k in 0..<needle.count {
            var b = buf[i + k]
            if b >= 0x41 && b <= 0x5A { b += 0x20 }
            if b != needle[k] { return false }
        }
        return true
    }

    private static func matchSpokenOpenTag(_ buf: UnsafeBufferPointer<UInt8>, at i: Int, limit: Int) -> Int? {
        guard matchASCIIPrefixCaseInsensitive(buf, at: i, limit: limit, needle: openSpokenBytes) else {
            return nil
        }
        let afterName = i + openSpokenBytes.count
        guard afterName < limit else { return nil }
        let next = buf[afterName]
        if next == 0x3E { // '>'
            return afterName + 1
        }
        // Must be whitespace/separator after <spoken (avoid matching <spokenfoo>)
        guard next == 0x20 || next == 0x09 || next == 0x0A || next == 0x0D || next == 0x2F else {
            return nil
        }
        if let close = findByte(0x3E, in: buf, from: afterName + 1, limit: limit) {
            return close + 1
        }
        return nil
    }

    @inline(__always)
    private static func isPathSegmentByte(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) // a-z
            || (b >= 0x41 && b <= 0x5A) // A-Z
            || (b >= 0x30 && b <= 0x39) // 0-9
            || b == 0x2E || b == 0x5F || b == 0x2D // . _ -
    }

    private static func matchAbsPath(
        _ buf: UnsafeBufferPointer<UInt8>,
        at start: Int,
        limit: Int,
        minSegments: Int
    ) -> (end: Int, lastSlash: Int)? {
        var i = start
        var segments = 0
        var lastSlash = start
        while i < limit && buf[i] == 0x2F {
            let slash = i
            i += 1
            let segStart = i
            while i < limit && isPathSegmentByte(buf[i]) { i += 1 }
            if i == segStart {
                i = slash
                break
            }
            segments += 1
            lastSlash = slash
        }
        guard segments >= minSegments else { return nil }
        return (i, lastSlash)
    }

    private static func fullAbsPathBasenameRange(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> Range<Int>? {
        guard let (pathEnd, lastSlash) = matchAbsPath(buf, at: start, limit: end, minSegments: 2),
              pathEnd == end else {
            return nil
        }
        return (lastSlash + 1)..<pathEnd
    }

    private static func shouldDropLongInlineCode(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        let byteLen = end - start
        guard byteLen > 35 else { return false }
        var hasTrigger = false
        var charCount = 0
        var i = start
        while i < end {
            let b = buf[i]
            if (b & 0xC0) != 0x80 { charCount += 1 }
            if b == 0x2F || b == 0x20 || (b == 0x2D && i + 1 < end && buf[i + 1] == 0x2D) {
                hasTrigger = true
            }
            i += 1
        }
        return charCount > 35 && hasTrigger
    }

    @inline(__always)
    private static func endsWithSoftPunctuation(_ bytes: [UInt8]) -> Bool {
        guard let last = bytes.last else { return true }
        // ASCII soft punctuation: . ! ? ; , :
        if last == 0x2E || last == 0x21 || last == 0x3F || last == 0x3B || last == 0x2C || last == 0x3A {
            return true
        }
        // 3-byte UTF-8 CJK soft punctuation
        let c = bytes.count
        if c >= 3 {
            let b0 = bytes[c - 3], b1 = bytes[c - 2], b2 = bytes[c - 1]
            if b0 == 0xE3 && b1 == 0x80 && b2 == 0x82 { return true } // 。
            if b0 == 0xEF && b1 == 0xBC && (b2 == 0x81 || b2 == 0x9F || b2 == 0x9B || b2 == 0x8C || b2 == 0x9A) {
                // ！ ？ ； ， ：
                return true
            }
        }
        return false
    }
}
