import Foundation

public enum TranscriptReader {
    private static let initialTailBytes: UInt64 = 256 * 1024

    public static func extractLatestReply(from transcriptPath: String) -> String {
        let url = URL(fileURLWithPath: transcriptPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ""
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        var windowSize = initialTailBytes

        while true {
            let isPartial = fileSize > windowSize
            let records = readTailRecords(from: url, maxBytes: windowSize, dropLeadingPartialLine: isPartial)

            var lastUserIndex: Int?
            for (idx, rec) in records.enumerated() where (rec["type"] as? String) == "USER_INPUT" {
                lastUserIndex = idx
            }

            if let reply = findLatestPlannerResponse(in: records, afterUserIndex: lastUserIndex, transcriptURL: url) {
                return reply
            }

            if !isPartial || lastUserIndex != nil {
                return ""
            }
            windowSize *= 2
        }
    }

    private static func findLatestPlannerResponse(
        in records: [[String: Any]],
        afterUserIndex: Int?,
        transcriptURL: URL
    ) -> String? {
        let startIndex = afterUserIndex.map { $0 + 1 } ?? 0
        guard startIndex < records.count else { return nil }

        for rec in records[startIndex...].reversed() {
            guard (rec["type"] as? String) == "PLANNER_RESPONSE" else { continue }
            guard let content = rec["content"] as? String,
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }

            if let truncated = rec["truncated_fields"] as? [String],
               truncated.contains("content"),
               let full = lookupFullContent(
                   transcriptURL: transcriptURL,
                   stepIndex: rec["step_index"]
               ) {
                return full
            }
            return content
        }
        return nil
    }

    private static func lookupFullContent(transcriptURL: URL, stepIndex: Any?) -> String? {
        guard let stepIndex else { return nil }
        let fullURL = transcriptURL.deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl")
        guard FileManager.default.fileExists(atPath: fullURL.path) else { return nil }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: fullURL.path)[.size] as? UInt64) ?? 0
        var windowSize = initialTailBytes

        while true {
            let isPartial = fileSize > windowSize
            let records = readTailRecords(from: fullURL, maxBytes: windowSize, dropLeadingPartialLine: isPartial)
            for rec in records.reversed() {
                if stepIndicesEqual(rec["step_index"], stepIndex),
                   let content = rec["content"] as? String,
                   !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return content
                }
            }
            if !isPartial {
                return nil
            }
            windowSize *= 2
        }
    }

    private static func stepIndicesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        if let l = lhs as? Int, let r = rhs as? Int { return l == r }
        if let l = lhs as? NSNumber, let r = rhs as? NSNumber { return l == r }
        if let l = lhs as? String, let r = rhs as? String { return l == r }
        return false
    }

    private static func readTailRecords(
        from url: URL,
        maxBytes: UInt64,
        dropLeadingPartialLine: Bool
    ) -> [[String: Any]] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            return []
        }

        let startOffset = fileSize > maxBytes ? fileSize - maxBytes : 0
        do {
            try handle.seek(toOffset: startOffset)
        } catch {
            return []
        }

        let data = (try? handle.readToEnd()) ?? Data()
        guard let text = String(data: data, encoding: .utf8) ?? decodeLossyTail(data) else {
            return []
        }

        var lines = text.components(separatedBy: .newlines)
        if dropLeadingPartialLine && startOffset > 0 && !lines.isEmpty {
            lines.removeFirst()
        }

        var records: [[String: Any]] = []
        records.reserveCapacity(lines.count)
        for raw in lines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            records.append(obj)
        }
        return records
    }

    private static func decodeLossyTail(_ data: Data) -> String? {
        // When slicing inside a multi-byte UTF-8 sequence, skip up to 3 leading continuation bytes.
        for skip in 1...min(3, data.count) {
            if let str = String(data: data.dropFirst(skip), encoding: .utf8) {
                return str
            }
        }
        return nil
    }
}
