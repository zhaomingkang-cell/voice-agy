import Darwin
import Foundation

public enum SpeechEventKind: String, Codable, Equatable, Sendable {
    case reply
    case question
    case error
    case limit
    case test
    case custom
}

public struct IPCRequest: Codable, Equatable, Sendable {
    public let cmd: String
    public let text: String?
    public let rawText: String?
    public let title: String?
    public let source: String?
    public let eventKind: SpeechEventKind?
    public let bypassDND: Bool?
    public let hasExplicitSpokenTag: Bool?

    public init(
        cmd: String,
        text: String? = nil,
        rawText: String? = nil,
        title: String? = nil,
        source: String? = nil,
        eventKind: SpeechEventKind? = nil,
        bypassDND: Bool? = nil,
        hasExplicitSpokenTag: Bool? = nil
    ) {
        self.cmd = cmd
        self.text = text
        self.rawText = rawText
        self.title = title
        self.source = source
        self.eventKind = eventKind
        self.bypassDND = bypassDND
        self.hasExplicitSpokenTag = hasExplicitSpokenTag
    }
}

public struct IPCResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let state: String?
    public let message: String?

    public init(ok: Bool, state: String? = nil, message: String? = nil) {
        self.ok = ok
        self.state = state
        self.message = message
    }
}

public final class IPCServer {
    private let socketURL: URL
    private let handler: (IPCRequest) async -> IPCResponse
    private let queue = DispatchQueue(label: "com.voice-agy.ipc-server", qos: .userInitiated)
    private var serverFD: Int32 = -1
    private var isRunning = false

    public init(
        socketURL: URL = VoicePaths.socketURL(),
        handler: @escaping (IPCRequest) async -> IPCResponse
    ) {
        self.socketURL = socketURL
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() throws {
        guard !isRunning else { return }

        let parent = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let path = socketURL.path
        guard path.utf8.count < 104 else {
            throw NSError(
                domain: "VoiceAgyIPC",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Socket 路径过长: \(path)"]
            )
        }

        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            let utf8 = Array(path.utf8)
            for (idx, byte) in utf8.enumerated() where idx < buf.count - 1 {
                buf[idx] = byte
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        chmod(path, 0o600)

        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        serverFD = fd
        isRunning = true

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stop() {
        isRunning = false
        if serverFD >= 0 {
            close(serverFD)
            serverFD = -1
        }
        unlink(socketURL.path)
    }

    private func acceptLoop() {
        while isRunning && serverFD >= 0 {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < 256 * 1024 {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            if chunk[..<n].contains(0x0A) { break }
        }

        if let newlineIdx = buffer.firstIndex(of: 0x0A) {
            buffer = buffer.subdata(in: 0..<newlineIdx)
        }

        guard let req = try? JSONDecoder().decode(IPCRequest.self, from: buffer) else {
            writeResponse(IPCResponse(ok: false, message: "无效请求"), to: fd)
            close(fd)
            return
        }

        let sem = DispatchSemaphore(value: 0)
        var response = IPCResponse(ok: false, message: "超时")
        Task {
            response = await self.handler(req)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2.0)
        writeResponse(response, to: fd)
        close(fd)
    }

    private func writeResponse(_ response: IPCResponse, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var total = 0
            while total < raw.count {
                let written = write(fd, base.advanced(by: total), raw.count - total)
                if written <= 0 { break }
                total += written
            }
        }
    }
}

public enum IPCClient {
    @discardableResult
    public static func send(
        _ request: IPCRequest,
        socketURL: URL = VoicePaths.socketURL(),
        timeoutMs: Int32 = 400
    ) -> IPCResponse? {
        let path = socketURL.path
        guard path.utf8.count < 104 else { return nil }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeoutMs / 1000), tv_usec: Int32((timeoutMs % 1000) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            let utf8 = Array(path.utf8)
            for (idx, byte) in utf8.enumerated() where idx < buf.count - 1 {
                buf[idx] = byte
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else { return nil }

        guard var payload = try? JSONEncoder().encode(request) else { return nil }
        payload.append(0x0A)
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var total = 0
            while total < raw.count {
                let written = write(fd, base.advanced(by: total), raw.count - total)
                if written <= 0 { break }
                total += written
            }
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while responseData.count < 64 * 1024 {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            responseData.append(buf, count: n)
            if buf[..<n].contains(0x0A) { break }
        }

        if let newlineIdx = responseData.firstIndex(of: 0x0A) {
            responseData = responseData.subdata(in: 0..<newlineIdx)
        }
        return try? JSONDecoder().decode(IPCResponse.self, from: responseData)
    }
}
