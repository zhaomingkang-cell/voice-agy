import Darwin
import Foundation

public enum EdgeDRM {
    public static let baseURL = "speech.platform.bing.com/consumer/speech/synthesize/readaloud"
    public static let trustedClientToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4"
    public static let wssURL = "wss://\(baseURL)/edge/v1?TrustedClientToken=\(trustedClientToken)"
    public static let voiceListURL = "https://\(baseURL)/voices/list?trustedclienttoken=\(trustedClientToken)"

    public static let chromiumFullVersion = "143.0.3650.75"
    public static let chromiumMajorVersion = "143"
    public static let secMsGecVersion = "2-\(chromiumFullVersion)"

    public static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/\(chromiumMajorVersion).0.0.0 Safari/537.36 " +
        "Edg/\(chromiumMajorVersion).0.0.0"

    private static let winEpoch: Double = 11_644_473_600
    private static let lock = NSLock()
    private static var clockSkewSeconds: Double = 0.0

    private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    private static let hexUpperASCII: [UInt8] = Array("0123456789ABCDEF".utf8)

    private static let cachedHTTPDateFormatters: [DateFormatter] = {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        return formats.map { fmt in
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(secondsFromGMT: 0)
            f.dateFormat = fmt
            return f
        }
    }()

    public static func currentUnixTimestamp() -> Double {
        lock.lock()
        let skew = clockSkewSeconds
        lock.unlock()
        return Date().timeIntervalSince1970 + skew
    }

    public static func adjustClockSkew(serverDateHeader: String) -> Bool {
        guard let serverDate = parseHTTPDate(serverDateHeader) else { return false }
        lock.lock()
        let clientTimestamp = Date().timeIntervalSince1970 + clockSkewSeconds
        clockSkewSeconds += (serverDate.timeIntervalSince1970 - clientTimestamp)
        lock.unlock()
        return true
    }

    public static func resetClockSkewForTesting() {
        lock.lock()
        clockSkewSeconds = 0.0
        lock.unlock()
    }

    public static func parseHTTPDate(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        for formatter in cachedHTTPDateFormatters {
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        return nil
    }

    public static func generateMUID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        arc4random_buf(&bytes, bytes.count)
        return bytesToUpperHex(bytes)
    }

    public static func generateConnectID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Zero-ICU-allocation POSIX `gmtime_r` formatter matching JS `Date.toUTCString()` format:
    /// `"EEE MMM dd yyyy HH:mm:ss GMT+0000 (Coordinated Universal Time)"`
    public static func jsUTCDateString(date: Date = Date()) -> String {
        var t = time_t(floor(date.timeIntervalSince1970))
        var utc = tm()
        gmtime_r(&t, &utc)
        let wday = Int(utc.tm_wday)
        let mon = Int(utc.tm_mon)
        let day = Int(utc.tm_mday)
        let year = Int(utc.tm_year) + 1900
        let hour = Int(utc.tm_hour)
        let min = Int(utc.tm_min)
        let sec = Int(utc.tm_sec)
        let wStr = (0..<7).contains(wday) ? weekdays[wday] : "Thu"
        let mStr = (0..<12).contains(mon) ? months[mon] : "Jan"
        return "\(wStr) \(mStr) \(twoDigit(day)) \(year) \(twoDigit(hour)):\(twoDigit(min)):\(twoDigit(sec)) GMT+0000 (Coordinated Universal Time)"
    }

    @inline(__always)
    private static func twoDigit(_ n: Int) -> String {
        if n < 10 { return "0\(n)" }
        return "\(n)"
    }

    @inline(__always)
    private static func bytesToUpperHex(_ bytes: [UInt8]) -> String {
        var out = [UInt8](repeating: 0, count: bytes.count * 2)
        for i in 0..<bytes.count {
            let b = bytes[i]
            out[i * 2] = hexUpperASCII[Int(b >> 4)]
            out[i * 2 + 1] = hexUpperASCII[Int(b & 0x0F)]
        }
        return String(decoding: out, as: UTF8.self)
    }

    public static func generateSecMsGEC(unixTimestamp: Double? = nil) -> String {
        var ticks = unixTimestamp ?? currentUnixTimestamp()
        ticks += winEpoch
        ticks -= ticks.truncatingRemainder(dividingBy: 300.0)
        ticks *= 1e9 / 100.0
        let input = String(format: "%.0f%@", ticks, trustedClientToken)
        let data = Array(input.utf8)
        let digest = sha256Digest(data)
        let (cs0, cs1) = cs64Digest(data, digest: digest)
        let csBytes: [UInt8] = [
            UInt8(truncatingIfNeeded: cs0),
            UInt8(truncatingIfNeeded: cs0 >> 8),
            UInt8(truncatingIfNeeded: cs0 >> 16),
            UInt8(truncatingIfNeeded: cs0 >> 24),
            UInt8(truncatingIfNeeded: cs1),
            UInt8(truncatingIfNeeded: cs1 >> 8),
            UInt8(truncatingIfNeeded: cs1 >> 16),
            UInt8(truncatingIfNeeded: cs1 >> 24),
        ]
        return "\(bytesToUpperHex(csBytes))-\(bytesToUpperHex(digest))"
    }

    // MARK: - v2 Token Digest (exact port of edge_tts/drm.py)

    private static let sha256Initial: [UInt32] = [
        0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
        0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
    ]
    private static let sha256State: [UInt32] = [
        0xFD9FBEA2, 0x91243CE7, 0xBE499094, 0xCD2E1E0A,
        0x6C006F49, 0x04BD35AB, 0xFEB0A7E4, 0x03EFFBD2,
    ]
    private static let sha256Schedule: [UInt32] = [
        0xEB24BF9E, 0x1558691F, 0xA0C09EE2, 0x0CFA32BA,
        0xA622EE8C, 0xD1DD9491, 0xC0DD25A0, 0xF9E70AB6,
        0xF0C31573, 0x7058CE4E, 0x7188E606, 0x00E5AB33,
        0xD258B060, 0x72766564,
    ]
    private static let sha256RoundConstants: [UInt32] = [
        0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
        0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
        0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
        0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
        0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
        0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
        0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
        0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
    ]
    private static let sha256Adjustment: UInt32 = 0xC9DC06A7
    private static let sha256BlockConstants: [UInt32] = {
        var c = sha256RoundConstants
        c[14] = sha256Adjustment
        return c
    }()
    private static let sha256Sigma0Adjustment: UInt32 = 0x059C0B80
    private static let sha256Sigma1Adjustment: UInt32 = 0x000B92C0

    private static let cs64Coefficients: [(UInt32, UInt32)] = [
        (0xE82E91B1, 0xB32700D0),
        (0x44DE24C6, 0x88DFF51D),
        (0x3BEB65BC, 0x29514038),
        (0xC89C5933, 0xB328CBDF),
        (0x8D1EC211, 0xD405B4D5),
        (0x314EF5D5, 0x26E55F3C),
        (0xE92491B1, 0x607801C6),
        (0xF0A5B9D5, 0x82B2C1FB),
        (0x06064CF3, 0xFA51A3DA),
        (0xDA79FA60, 0x207CC464),
        (0xBED20560, 0x3C3C74F3),
        (0x89F9C9F8, 0xD2D14B61),
        (0x35FA38C6, 0xBB04A2C1),
        (0xCB49E3C6, 0xC5626167),
    ]
    private static let cs64Factor: UInt32 = 0x82893933
    private static let cs64Adjustment0: UInt32 = 0xF2F90B1A
    private static let cs64Adjustment1: UInt32 = 0x0B1A0000

    @inline(__always)
    private static func rotr(_ value: UInt32, _ bits: UInt32) -> UInt32 {
        (value >> bits) | (value << (32 - bits))
    }

    @inline(__always)
    private static func rol16(_ value: UInt32) -> UInt32 {
        (value << 16) | (value >> 16)
    }

    @inline(__always)
    private static func sigma0(_ value: UInt32) -> UInt32 {
        rotr(value, 7) ^ rotr(value, 18) ^ (value >> 3)
    }

    @inline(__always)
    private static func sigma1(_ value: UInt32) -> UInt32 {
        rotr(value, 17) ^ rotr(value, 19) ^ (value >> 10)
    }

    private static func expandSchedule(_ words: inout [UInt32], from firstWord: Int = 16) {
        for index in firstWord..<64 {
            let s1 = sigma1(words[index - 2])
            let s0 = sigma0(words[index - 15])
            words.append(s1 &+ words[index - 7] &+ s0 &+ words[index - 16])
        }
    }

    private static func runRounds(_ state: [UInt32], words: [UInt32], firstRound: Int = 0) -> [UInt32] {
        var a = state[0], b = state[1], c = state[2], d = state[3]
        var e = state[4], f = state[5], g = state[6], h = state[7]
        let constants = firstRound == 14 ? sha256BlockConstants : sha256RoundConstants

        for index in firstRound..<64 {
            let capS1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ ((~e) & g)
            let t1 = h &+ capS1 &+ ch &+ constants[index] &+ words[index]
            let capS0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let t2 = capS0 &+ maj

            h = g
            g = f
            f = e
            e = d &+ t1
            d = c
            c = b
            b = a
            a = t1 &+ t2
        }
        return [a, b, c, d, e, f, g, h]
    }

    private static func sha256Init(_ prefix7: ArraySlice<UInt8>) -> [UInt32] {
        let base = prefix7.startIndex
        var words = [UInt32](repeating: 0, count: 14)
        words.reserveCapacity(64)
        words.append(
            (UInt32(prefix7[base]) << 16) |
            (UInt32(prefix7[base + 1]) << 8) |
            UInt32(prefix7[base + 2])
        )
        words.append(
            (UInt32(prefix7[base + 3]) << 24) |
            (UInt32(prefix7[base + 4]) << 16) |
            (UInt32(prefix7[base + 5]) << 8) |
            UInt32(prefix7[base + 6])
        )

        for index in 16..<30 {
            var value = sha256Schedule[index - 16]
            if index - 2 >= 14 {
                let s1 = sigma1(words[index - 2])
                value = value &+ (index == 16 ? (s1 ^ sha256Sigma1Adjustment) : s1)
            }
            if index - 7 >= 14 {
                value = value &+ words[index - 7]
            }
            if index - 15 >= 14 {
                let s0 = sigma0(words[index - 15])
                value = value &+ (index == 29 ? (s0 ^ sha256Sigma0Adjustment) : s0)
            }
            words.append(value)
        }

        let word30 = sigma1(words[28]) &+ words[23] &+ sigma0(words[15]) &+ words[14] &+ sha256Adjustment &- sha256RoundConstants[14]
        words.append(word30)
        expandSchedule(&words, from: 31)
        let working = runRounds(sha256State, words: words, firstRound: 14)
        return zip(sha256Initial, working).map { $0 &+ $1 }
    }

    private static func sha256Digest(_ data: [UInt8]) -> [UInt8] {
        precondition(data.count >= 7, "Token data must contain at least 7 bytes")
        let bitLength = UInt64(57 + data.count) * 8
        var padded = Array(data[7...])
        padded.append(0x80)
        let rem = (55 - (57 + data.count)) % 64
        let zeroCount = rem >= 0 ? rem : rem + 64
        padded.append(contentsOf: repeatElement(0, count: zeroCount))
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8(truncatingIfNeeded: bitLength >> shift))
        }

        var state = sha256Init(data[0..<7])
        var offset = 0
        while offset < padded.count {
            var words: [UInt32] = []
            words.reserveCapacity(64)
            for i in 0..<16 {
                let p = offset + i * 4
                let w = (UInt32(padded[p]) << 24) |
                        (UInt32(padded[p + 1]) << 16) |
                        (UInt32(padded[p + 2]) << 8) |
                        UInt32(padded[p + 3])
                words.append(w)
            }
            expandSchedule(&words)
            let working = runRounds(state, words: words)
            for i in 0..<8 {
                state[i] = state[i] &+ working[i]
            }
            offset += 64
        }

        var out: [UInt8] = []
        out.reserveCapacity(32)
        for word in state {
            out.append(UInt8(truncatingIfNeeded: word >> 24))
            out.append(UInt8(truncatingIfNeeded: word >> 16))
            out.append(UInt8(truncatingIfNeeded: word >> 8))
            out.append(UInt8(truncatingIfNeeded: word))
        }
        return out
    }

    private static func cs64Digest(_ data: [UInt8], digest: [UInt8]) -> (UInt32, UInt32) {
        let keyA = (UInt32(digest[0]) | (UInt32(digest[1]) << 8) | (UInt32(digest[2]) << 16) | (UInt32(digest[3]) << 24)) | 1
        let keyB = (UInt32(digest[4]) | (UInt32(digest[5]) << 8) | (UInt32(digest[6]) << 16) | (UInt32(digest[7]) << 24)) | 1
        let factor0 = keyA &* cs64Factor
        let factor1 = keyB &* cs64Factor

        var terms: [UInt32] = []
        var offsets: [UInt32] = []
        for (idx, pair) in cs64Coefficients.enumerated() {
            terms.append(pair.0 &* (idx % 2 == 0 ? factor0 : factor1))
            offsets.append(pair.1)
        }

        var prefixed = [UInt8](repeating: 0, count: 1 + data.count)
        prefixed.replaceSubrange(1..., with: data)
        let padCount = (4 - (prefixed.count % 4)) % 4
        if padCount > 0 {
            prefixed.append(contentsOf: repeatElement(0, count: padCount))
        }
        var words: [UInt32] = []
        words.reserveCapacity(prefixed.count / 4 + 1)
        var pos = 0
        while pos < prefixed.count {
            let w = UInt32(prefixed[pos]) |
                    (UInt32(prefixed[pos + 1]) << 8) |
                    (UInt32(prefixed[pos + 2]) << 16) |
                    (UInt32(prefixed[pos + 3]) << 24)
            words.append(w)
            pos += 4
        }
        if words.count % 2 == 1 {
            words.append(0)
        }

        for (idx, word) in words.enumerated() {
            var term = word &* (idx % 2 == 0 ? keyA : keyB)
            var offset = rol16(word) &* (idx % 2 == 0 ? 0xEF0569FB : 0xC31713DB)
            if idx == 0 {
                term = term &+ (cs64Adjustment0 &* factor0)
                offset = offset &+ cs64Adjustment1
            }
            terms.append(term)
            offsets.append(offset)
        }

        var swapAcc: UInt32 = 0
        var swapLast: UInt32 = 0
        var state: UInt32 = 0
        var acc: UInt32 = 0

        var idx = 0
        while idx < terms.count {
            let x = terms[idx]
            let y = terms[idx + 1]

            var t = rol16(offsets[idx] &+ x)
            var q = t &* 0x76F50F34
            swapAcc = swapAcc &+ (rol16(q) &* 0xC3EFEA97 &+ q)

            t = rol16(offsets[idx + 1] &+ y)
            q = t &* 0x1881CE3C
            swapLast = rol16(q) &* 0x35BD1EC9 &+ q
            swapAcc = swapAcc &+ swapLast

            state = state &* keyA &+ x
            state = rol16(state) &* 0xCF98B111
            state = rol16(state) &* 0x87085B9F
            state = rol16(state) &* 0x12CEB96D
            state = rol16(state) &* 0x257E1D83
            acc = acc &+ state

            t = state &* keyB &+ y
            t = rol16(t) &* 0xA27416F5
            t = rol16(t) &* 0xD38396FF
            state = rol16(rol16(t) &* 0x7C932B89) &* 0xBFA49F69
            acc = acc &+ state

            idx += 2
        }

        return (swapLast ^ state, swapAcc ^ acc)
    }
}
