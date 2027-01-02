import Darwin
import Foundation

public enum TranscriptReader {
    /// 64 KB chunk matches Apple Silicon L1d cache size and avoids double-reading windows.
    private static let chunkSize = 64 * 1024

    private static let plannerNeedle = Array("PLANNER_RESPONSE".utf8)
    private static let userInputNeedle = Array("USER_INPUT".utf8)
    private static let stepIndexNeedle = Array("step_index".utf8)

    public static func extractLatestReply(from transcriptPath: String) -> String {
        let transcriptURL = URL(fileURLWithPath: transcriptPath)
        var foundReply: String?

        scanLinesInReverse(path: transcriptPath) { lineBuf in
            let hasPlanner = containsBytes(haystack: lineBuf, needle: plannerNeedle)
            let hasUser = containsBytes(haystack: lineBuf, needle: userInputNeedle)
            guard hasPlanner || hasUser else {
                return .continue
            }

            let lineData = Data(bytes: lineBuf.baseAddress!, count: lineBuf.count)
            guard let rec = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let type = rec["type"] as? String else {
                return .continue
            }

            if type == "USER_INPUT" {
                // Reached the start of the current turn without finding a planner reply.
                return .stop
            }

            if type == "PLANNER_RESPONSE",
               let content = rec["content"] as? String,
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let truncated = rec["truncated_fields"] as? [String],
                   truncated.contains("content"),
                   let full = lookupFullContent(
                       transcriptURL: transcriptURL,
                       stepIndex: rec["step_index"]
                   ) {
                    foundReply = full
                } else {
                    foundReply = content
                }
                return .stop
            }

            return .continue
        }

        return foundReply ?? ""
    }

    private static func lookupFullContent(transcriptURL: URL, stepIndex: Any?) -> String? {
        guard let stepIndex else { return nil }
        let fullURL = transcriptURL.deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl")
        let stepBytes = stepIndexNeedleBytes(for: stepIndex)
        var foundContent: String?

        scanLinesInReverse(path: fullURL.path) { lineBuf in
            guard containsBytes(haystack: lineBuf, needle: stepIndexNeedle) else {
                return .continue
            }
            if let stepBytes, !containsBytes(haystack: lineBuf, needle: stepBytes) {
                return .continue
            }
            let lineData = Data(bytes: lineBuf.baseAddress!, count: lineBuf.count)
            guard let rec = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                return .continue
            }
            if stepIndicesEqual(rec["step_index"], stepIndex),
               let content = rec["content"] as? String,
               !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                foundContent = content
                return .stop
            }
            return .continue
        }

        return foundContent
    }

    private static func stepIndexNeedleBytes(for stepIndex: Any) -> [UInt8]? {
        if let intVal = stepIndex as? Int {
            return Array(String(intVal).utf8)
        }
        if let numVal = stepIndex as? NSNumber {
            return Array(numVal.stringValue.utf8)
        }
        if let strVal = stepIndex as? String, !strVal.isEmpty {
            return Array(strVal.utf8)
        }
        return nil
    }

    private static func stepIndicesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        if let l = lhs as? Int, let r = rhs as? Int { return l == r }
        if let l = lhs as? NSNumber, let r = rhs as? NSNumber { return l == r }
        if let l = lhs as? String, let r = rhs as? String { return l == r }
        return false
    }

    private enum ScanControl {
        case `continue`
        case stop
    }

    /// Reads the file strictly backward in 64 KB `pread` chunks, never re-reading any byte.
    /// Passes zero-copy `UnsafeRawBufferPointer` slices for single-chunk lines in reverse order.
    private static func scanLinesInReverse(path: String, visitor: (UnsafeRawBufferPointer) -> ScanControl) {
        let fd = path.withCString { Darwin.open($0, O_RDONLY) }
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return }

        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { buffer.deallocate() }

        var cursor = Int64(st.st_size)
        // Pieces of a line that spans chunk boundaries, stored in reverse order (tail piece first).
        var trailingPieces: [[UInt8]] = []
        var trailingTotalBytes = 0

        @inline(__always)
        func emitLine(prefixStart: Int, prefixEnd: Int) -> ScanControl {
            var trimmedEnd = prefixEnd
            var trimmedStart = prefixStart

            if trailingPieces.isEmpty {
                while trimmedEnd > trimmedStart && isASCIIWhitespace(buffer[trimmedEnd - 1]) {
                    trimmedEnd -= 1
                }
                while trimmedStart < trimmedEnd && isASCIIWhitespace(buffer[trimmedStart]) {
                    trimmedStart += 1
                }
                guard trimmedEnd > trimmedStart else { return .continue }
                return visitor(UnsafeRawBufferPointer(start: buffer.advanced(by: trimmedStart), count: trimmedEnd - trimmedStart))
            }

            let prefixCount = prefixEnd - prefixStart
            var stitched = [UInt8]()
            stitched.reserveCapacity(prefixCount + trailingTotalBytes)
            if prefixCount > 0 {
                stitched.append(contentsOf: UnsafeBufferPointer(start: buffer.advanced(by: prefixStart), count: prefixCount))
            }
            for piece in trailingPieces.reversed() {
                stitched.append(contentsOf: piece)
            }
            trailingPieces.removeAll(keepingCapacity: true)
            trailingTotalBytes = 0

            var s = 0
            var e = stitched.count
            while e > s && isASCIIWhitespace(stitched[e - 1]) { e -= 1 }
            while s < e && isASCIIWhitespace(stitched[s]) { s += 1 }
            guard e > s else { return .continue }
            return stitched.withUnsafeBytes { raw in
                visitor(UnsafeRawBufferPointer(start: raw.baseAddress!.advanced(by: s), count: e - s))
            }
        }

        while cursor > 0 {
            let toRead = Int(min(Int64(chunkSize), cursor))
            let readOffset = cursor - Int64(toRead)
            var bytesRead = 0
            while bytesRead < toRead {
                let n = Darwin.pread(fd, buffer.advanced(by: bytesRead), toRead - bytesRead, off_t(readOffset + Int64(bytesRead)))
                if n > 0 {
                    bytesRead += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            guard bytesRead > 0 else { break }
            cursor = readOffset

            var lineEnd = bytesRead
            var i = bytesRead
            while i > 0 {
                i -= 1
                if buffer[i] == 0x0A { // '\n'
                    if emitLine(prefixStart: i + 1, prefixEnd: lineEnd) == .stop {
                        return
                    }
                    lineEnd = i
                }
            }

            if lineEnd > 0 {
                let piece = Array(UnsafeBufferPointer(start: buffer, count: lineEnd))
                trailingPieces.append(piece)
                trailingTotalBytes += piece.count
            }
        }

        if !trailingPieces.isEmpty {
            _ = emitLine(prefixStart: 0, prefixEnd: 0)
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A
    }

    @inline(__always)
    private static func containsBytes(haystack: UnsafeRawBufferPointer, needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        return needle.withUnsafeBytes { nRaw in
            memmem(haystack.baseAddress!, haystack.count, nRaw.baseAddress!, nRaw.count) != nil
        }
    }
}
