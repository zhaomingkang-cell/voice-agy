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

private func setNonBlockingAndNoSigPipe(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL, 0)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
}

/// Non-blocking kqueue-backed Unix Domain Socket server (DispatchSource).
/// Supports concurrent clients without head-of-line blocking or 256 KB truncation.
public final class IPCServer: @unchecked Sendable {
    public static let maxRequestBytes = 16 * 1024 * 1024 // 16 MB safety limit

    private let socketURL: URL
    private let handler: @Sendable (IPCRequest) async -> IPCResponse
    private let ioQueue = DispatchQueue(label: "com.voice-agy.ipc-server", qos: .userInitiated)
    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var isRunning = false
    private var activeConnections: [Int32: ClientConnection] = [:]

    public init(
        socketURL: URL = VoicePaths.socketURL(),
        handler: @escaping @Sendable (IPCRequest) async -> IPCResponse
    ) {
        self.socketURL = socketURL
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() throws {
        var startError: Error?
        ioQueue.sync {
            guard !isRunning else { return }
            do {
                try startLocked()
            } catch {
                startError = error
            }
        }
        if let startError {
            throw startError
        }
    }

    private func startLocked() throws {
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
        setNonBlockingAndNoSigPipe(fd)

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

        guard listen(fd, 64) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        serverFD = fd
        isRunning = true

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            close(fd)
        }
        acceptSource = source
        source.resume()
    }

    public func stop() {
        ioQueue.sync {
            guard isRunning || serverFD >= 0 else { return }
            isRunning = false
            for conn in activeConnections.values {
                conn.closeConnection()
            }
            activeConnections.removeAll()
            if let source = acceptSource {
                acceptSource = nil
                serverFD = -1
                source.cancel()
            } else if serverFD >= 0 {
                close(serverFD)
                serverFD = -1
            }
            unlink(socketURL.path)
        }
    }

    private func acceptPendingConnections() {
        guard isRunning, serverFD >= 0 else { return }
        while true {
            let clientFD = accept(serverFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                // EAGAIN / EWOULDBLOCK means no more pending connections.
                break
            }
            setNonBlockingAndNoSigPipe(clientFD)
            let conn = ClientConnection(
                fd: clientFD,
                queue: ioQueue,
                maxRequestBytes: Self.maxRequestBytes,
                onRequest: { [weak self] request, connection in
                    guard let self else {
                        connection.sendAndClose(IPCResponse(ok: false, message: "服务已停止"))
                        return
                    }
                    let handler = self.handler
                    Task {
                        let response = await handler(request)
                        self.ioQueue.async {
                            connection.sendAndClose(response)
                        }
                    }
                },
                onClosed: { [weak self] fd in
                    self?.activeConnections.removeValue(forKey: fd)
                }
            )
            activeConnections[clientFD] = conn
            conn.startReading()
        }
    }

    private final class ClientConnection: @unchecked Sendable {
        private let fd: Int32
        private let queue: DispatchQueue
        private let maxRequestBytes: Int
        private let onRequest: (IPCRequest, ClientConnection) -> Void
        private let onClosed: (Int32) -> Void

        private var readSource: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        private var timeoutWorkItem: DispatchWorkItem?
        private var readBuffer = Data()
        private var writeBuffer = Data()
        private var writeOffset = 0
        private var closed = false
        private var requestDispatched = false

        init(
            fd: Int32,
            queue: DispatchQueue,
            maxRequestBytes: Int,
            onRequest: @escaping (IPCRequest, ClientConnection) -> Void,
            onClosed: @escaping (Int32) -> Void
        ) {
            self.fd = fd
            self.queue = queue
            self.maxRequestBytes = maxRequestBytes
            self.onRequest = onRequest
            self.onClosed = onClosed
        }

        func startReading() {
            let work = DispatchWorkItem { [weak self] in
                self?.closeConnection()
            }
            timeoutWorkItem = work
            queue.asyncAfter(deadline: .now() + 5.0, execute: work)

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                self?.handleReadable()
            }
            readSource = source
            source.resume()
        }

        private func handleReadable() {
            guard !closed, !requestDispatched else { return }
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    if let newlinePos = chunk[..<n].firstIndex(of: 0x0A) {
                        readBuffer.append(chunk, count: newlinePos)
                        finishReadingAndDispatch()
                        return
                    }
                    readBuffer.append(chunk, count: n)
                    if readBuffer.count > maxRequestBytes {
                        sendAndClose(IPCResponse(ok: false, message: "请求过大"))
                        return
                    }
                } else if n == 0 {
                    finishReadingAndDispatch()
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    closeConnection()
                    return
                }
            }
        }

        private func finishReadingAndDispatch() {
            requestDispatched = true
            readSource?.cancel()
            readSource = nil

            guard !readBuffer.isEmpty,
                  let req = try? JSONDecoder().decode(IPCRequest.self, from: readBuffer) else {
                sendAndClose(IPCResponse(ok: false, message: "无效请求"))
                return
            }
            readBuffer.removeAll(keepingCapacity: false)
            onRequest(req, self)
        }

        func sendAndClose(_ response: IPCResponse) {
            guard !closed else { return }
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            readSource?.cancel()
            readSource = nil

            guard var encoded = try? JSONEncoder().encode(response) else {
                closeConnection()
                return
            }
            encoded.append(0x0A)
            writeBuffer = encoded
            writeOffset = 0
            flushWriteBuffer()
        }

        private func flushWriteBuffer() {
            guard !closed else { return }
            let remaining = writeBuffer.count - writeOffset
            if remaining <= 0 {
                closeConnection()
                return
            }

            let finished = writeBuffer.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                while writeOffset < writeBuffer.count {
                    let written = Darwin.write(fd, base.advanced(by: writeOffset), writeBuffer.count - writeOffset)
                    if written > 0 {
                        writeOffset += written
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        return false
                    } else {
                        return true
                    }
                }
                return true
            }

            if finished {
                closeConnection()
            } else if writeSource == nil {
                let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in
                    self?.flushWriteBuffer()
                }
                writeSource = source
                source.resume()
            }
        }

        func closeConnection() {
            guard !closed else { return }
            closed = true
            timeoutWorkItem?.cancel()
            timeoutWorkItem = nil
            readSource?.cancel()
            readSource = nil
            writeSource?.cancel()
            writeSource = nil
            close(fd)
            onClosed(fd)
        }
    }
}

public enum IPCClient {
    private static let maxResponseBytes = 1024 * 1024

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
        setNonBlockingAndNoSigPipe(fd)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            let utf8 = Array(path.utf8)
            for (idx, byte) in utf8.enumerated() where idx < buf.count - 1 {
                buf[idx] = byte
            }
        }

        let deadline = ContinuousClock.now.advanced(by: .milliseconds(max(10, Int(timeoutMs))))

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connectResult != 0 {
            if errno != EINPROGRESS { return nil }
            guard waitPoll(fd: fd, events: Int16(POLLOUT), deadline: deadline) else { return nil }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0, soError == 0 else {
                return nil
            }
        }

        guard var payload = try? JSONEncoder().encode(request) else { return nil }
        payload.append(0x0A)

        let wroteAll = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var total = 0
            while total < raw.count {
                let written = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                if written > 0 {
                    total += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    guard waitPoll(fd: fd, events: Int16(POLLOUT), deadline: deadline) else { return false }
                } else {
                    return false
                }
            }
            return true
        }
        guard wroteAll else { return nil }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while responseData.count < maxResponseBytes {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if let nl = buf[..<n].firstIndex(of: 0x0A) {
                    responseData.append(buf, count: nl)
                    break
                }
                responseData.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                guard waitPoll(fd: fd, events: Int16(POLLIN), deadline: deadline) else { return nil }
            } else {
                return nil
            }
        }

        return try? JSONDecoder().decode(IPCResponse.self, from: responseData)
    }

    @inline(__always)
    private static func waitPoll(fd: Int32, events: Int16, deadline: ContinuousClock.Instant) -> Bool {
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let msDouble = Double(remaining.components.seconds) * 1000.0 + Double(remaining.components.attoseconds) / 1e15
            if msDouble <= 0 { return false }
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let rc = Darwin.poll(&pfd, 1, Int32(ceil(msDouble)))
            if rc > 0 {
                return (pfd.revents & (events | Int16(POLLHUP))) != 0 && (pfd.revents & Int16(POLLERR | POLLNVAL)) == 0
            }
            if rc == 0 { return false }
            if errno != EINTR { return false }
        }
    }
}
