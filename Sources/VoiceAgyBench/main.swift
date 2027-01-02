import Foundation
import VoiceAgyCore

let args = Set(CommandLine.arguments.dropFirst())
let runNetwork = args.contains("--network")

func measureMs(_ label: String, bytes: Int = 0, iters: Int = 40, warmup: Int = 3, _ block: () -> Void) {
    for _ in 0..<warmup { block() }
    var samples: [Double] = []
    samples.reserveCapacity(iters)
    for _ in 0..<iters {
        let t0 = ContinuousClock.now
        block()
        let dt = t0.duration(to: .now)
        let ms = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
        samples.append(ms)
    }
    samples.sort()
    let minV = samples[0]
    let p50 = samples[samples.count / 2]
    let p99 = samples[min(samples.count - 1, Int(Double(samples.count) * 0.99))]
    if bytes > 0 {
        let mbps = (Double(bytes) / (1024.0 * 1024.0)) / (p50 / 1000.0)
        print(String(format: "%-42s min=%7.3fms  p50=%7.3fms  p99=%7.3fms  (%.0f MB/s)",
                     (label as NSString).utf8String!, minV, p50, p99, mbps))
    } else {
        print(String(format: "%-42s min=%7.3fms  p50=%7.3fms  p99=%7.3fms",
                     (label as NSString).utf8String!, minV, p50, p99))
    }
}

print("=== VoiceAgyBench (Apple Silicon Release) ===")

// 1. TextCleaner benchmarks
let mdBlock = "# 标题\n\n这是一段包含 `code` 和 [link](https://example.com) 以及 `/Users/demo/a/b/c/File.swift` 的长回复。\n\n```swift\n"
    + String(repeating: "let x = 1\n", count: 200)
    + "```\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n"
let md42k = String(repeating: mdBlock, count: 20) + "\n## 结论\n已完成全部优化，性能提升显著。"
let md200k = String(repeating: mdBlock, count: 95) + "\n## 结论\n已完成大规模压力测试。"

measureMs("TextCleaner.clean(42KB, summary)", bytes: md42k.utf8.count, iters: 100) {
    _ = TextCleaner.cleanMarkdownForSpeech(md42k, mode: .summary, maxChars: 300)
}
measureMs("TextCleaner.heuristic(42KB)", bytes: md42k.utf8.count, iters: 100) {
    _ = TextCleaner.extractHeuristicSummary(md42k, maxChars: 300)
}
measureMs("TextCleaner.extractSpokenTag(42KB)", bytes: md42k.utf8.count, iters: 100) {
    _ = TextCleaner.extractSpokenTag(from: md42k)
}
measureMs("TextCleaner.analyzeForSpeech(42KB)", bytes: md42k.utf8.count, iters: 100) {
    _ = TextCleaner.analyzeForSpeech(md42k, config: VoiceConfig())
}
measureMs("TextCleaner.clean(200KB stress)", bytes: md200k.utf8.count, iters: 30) {
    _ = TextCleaner.cleanMarkdownForSpeech(md200k, mode: .summary, maxChars: 300)
}

// 2. TranscriptReader benchmarks
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("va-bench-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

let tr4m = tmpDir.appendingPathComponent("tr_4m.jsonl")
var lines4m = ""
for i in 0..<1000 {
    lines4m += "{\"type\":\"TOOL_RESULT\",\"step_index\":\(i),\"content\":\"\(String(repeating: "y", count: 4000))\"}\n"
}
lines4m += "{\"type\":\"USER_INPUT\",\"step_index\":1001,\"content\":\"hello\"}\n"
let escapedReply = md42k.replacingOccurrences(of: "\\", with: "\\\\")
    .replacingOccurrences(of: "\"", with: "\\\"")
    .replacingOccurrences(of: "\n", with: "\\n")
lines4m += "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":1002,\"content\":\"\(escapedReply)\"}\n"
for i in 1003..<1100 {
    lines4m += "{\"type\":\"LOG\",\"step_index\":\(i),\"content\":\"\(String(repeating: "z", count: 4000))\"}\n"
}
try! lines4m.write(to: tr4m, atomically: true, encoding: .utf8)

let tr16m = tmpDir.appendingPathComponent("tr_16m.jsonl")
var lines16m = ""
for i in 0..<4000 {
    lines16m += "{\"type\":\"TOOL_RESULT\",\"step_index\":\(i),\"content\":\"\(String(repeating: "y", count: 4000))\"}\n"
}
lines16m += "{\"type\":\"USER_INPUT\",\"step_index\":4001,\"content\":\"hello\"}\n"
lines16m += "{\"type\":\"PLANNER_RESPONSE\",\"step_index\":4002,\"content\":\"已完成重构。\"}\n"
try! lines16m.write(to: tr16m, atomically: true, encoding: .utf8)

measureMs("TranscriptReader(4.4MB, 400KB from EOF)", iters: 50) {
    let r = TranscriptReader.extractLatestReply(from: tr4m.path)
    precondition(!r.isEmpty)
}
measureMs("TranscriptReader(16MB, 100B from EOF)", iters: 50) {
    let r = TranscriptReader.extractLatestReply(from: tr16m.path)
    precondition(r == "已完成重构。")
}

// 3. EdgeDRM benchmarks
measureMs("EdgeDRM.generateSecMsGEC", iters: 500) {
    _ = EdgeDRM.generateSecMsGEC()
}
measureMs("EdgeDRM.jsUTCDateString", iters: 500) {
    _ = EdgeDRM.jsUTCDateString()
}
measureMs("EdgeDRM.generateMUID", iters: 500) {
    _ = EdgeDRM.generateMUID()
}

// 4. AudioEnvironmentMonitor snapshot benchmark
let monitor = AudioEnvironmentMonitor()
monitor.start()
defer { monitor.stop() }
measureMs("AudioEnvironmentMonitor.snapshot (x1000)", iters: 200) {
    for _ in 0..<1000 {
        _ = monitor.currentSnapshot(targetBundleIDs: ["com.google.antigravity"])
    }
}

// 5. IPC kqueue round-trip benchmarks (small + 512KB)
let sockURL = URL(fileURLWithPath: "/tmp/va-bench-\(String(UUID().uuidString.prefix(8))).sock")
defer { unlink(sockURL.path) }
let ipcServer = IPCServer(socketURL: sockURL) { req in
    IPCResponse(ok: true, state: "idle", message: "len:\(req.rawText?.utf8.count ?? 0)")
}
try! ipcServer.start()
defer { ipcServer.stop() }

let smallReq = IPCRequest(cmd: "ping")
measureMs("IPC round-trip (small ping)", iters: 100) {
    let r = IPCClient.send(smallReq, socketURL: sockURL, timeoutMs: 1000)
    precondition(r?.ok == true)
}

let bigPayload = String(repeating: "a", count: 512 * 1024)
let bigReq = IPCRequest(cmd: "speak", text: "ok", rawText: bigPayload)
measureMs("IPC round-trip (512KB rawText)", bytes: 512 * 1024, iters: 40) {
    let r = IPCClient.send(bigReq, socketURL: sockURL, timeoutMs: 1000)
    precondition(r?.ok == true && r?.message == "len:\(512 * 1024)")
}

// 6. Optional live Edge-TTS cold vs pre-warmed streaming TTFA benchmark
if runNetwork {
    print("\n=== Live Edge-TTS Streaming TTFA ===")
    let sem = DispatchSemaphore(value: 0)
    Task {
        func msSince(_ t: ContinuousClock.Instant) -> Double {
            let d = t.duration(to: .now)
            return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        }

        // Cold request (no warm-up)
        await EdgeTTS.invalidatePool()
        let tCold = ContinuousClock.now
        var coldTTFA: Double?
        var coldBytes = 0
        do {
            for try await slice in EdgeTTS.synthesizeStream(
                text: "这是一次冷启动流式语音合成首帧延迟测试。",
                voice: VoiceConfig.defaultVoice,
                rate: "+15%",
                volume: "+0%",
                pitch: "+0Hz",
                proxyMode: .direct,
                timeout: 8.0
            ) {
                if coldTTFA == nil { coldTTFA = msSince(tCold) }
                coldBytes += slice.count
            }
            print(String(format: "EdgeTTS Turn 1 (cold stream):   TTFA=%6.1fms  total=%6.1fms  bytes=%d",
                         coldTTFA ?? -1, msSince(tCold), coldBytes))
        } catch {
            print("EdgeTTS cold error: \(error)")
        }

        // Pre-warmed reused request (immediately after Turn 1 returned WS to pool!)
        let tWarm = ContinuousClock.now
        var warmTTFA: Double?
        var warmBytes = 0
        do {
            for try await slice in EdgeTTS.synthesizeStream(
                text: "这是一次复用预热连接后的流式首帧延迟测试，零握手开销。",
                voice: VoiceConfig.defaultVoice,
                rate: "+15%",
                volume: "+0%",
                pitch: "+0Hz",
                proxyMode: .direct,
                timeout: 8.0
            ) {
                if warmTTFA == nil { warmTTFA = msSince(tWarm) }
                warmBytes += slice.count
            }
            print(String(format: "EdgeTTS Turn 2 (reused stream): TTFA=%6.1fms  total=%6.1fms  bytes=%d",
                         warmTTFA ?? -1, msSince(tWarm), warmBytes))
        } catch {
            print("EdgeTTS warm error: \(error)")
        }

        // Also test Happy Eyeballs (.system)
        await EdgeTTS.invalidatePool()
        let tSys = ContinuousClock.now
        var sysTTFA: Double?
        var sysBytes = 0
        do {
            for try await slice in EdgeTTS.synthesizeStream(
                text: "代理竞速测试。",
                voice: VoiceConfig.defaultVoice,
                rate: "+15%",
                volume: "+0%",
                pitch: "+0Hz",
                proxyMode: .system,
                timeout: 8.0
            ) {
                if sysTTFA == nil { sysTTFA = msSince(tSys) }
                sysBytes += slice.count
            }
            print(String(format: "EdgeTTS HappyEyeballs(.system): TTFA=%6.1fms  total=%6.1fms  bytes=%d",
                         sysTTFA ?? -1, msSince(tSys), sysBytes))
        } catch {
            print("EdgeTTS HappyEyeballs error: \(error)")
        }

        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 25.0)
}
