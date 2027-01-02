import AudioToolbox
import Foundation
import os

public enum StreamingAudioError: LocalizedError, Sendable {
    case openStreamFailed(OSStatus)
    case parseFailed(OSStatus)
    case createQueueFailed(OSStatus)
    case startQueueFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .openStreamFailed(let st): return "无法打开流式音频解析器 (\(st))"
        case .parseFailed(let st): return "流式音频解析失败 (\(st))"
        case .createQueueFailed(let st): return "无法创建音频输出队列 (\(st))"
        case .startQueueFailed(let st): return "无法启动音频输出队列 (\(st))"
        }
    }
}

/// Real-time native AudioToolbox streaming player (AudioFileStream + AudioQueue).
/// Starts playback as soon as the first decoded audio packets arrive — zero EOF buffering.
public final class StreamingAudioPlayer: @unchecked Sendable {
    private static let bufferPoolCount = 6
    private static let defaultBufferByteCapacity = 16 * 1024
    private static let maxPacketDescsPerBuffer = 128

    private final class CallbackGuard: @unchecked Sendable {
        let disposed = OSAllocatedUnfairLock<Bool>(initialState: false)
    }

    private struct PendingChunk {
        let data: Data
        let packetDescs: [AudioStreamPacketDescription]?
    }

    private let ioQueue = DispatchQueue(label: "com.voice-agy.audio-stream", qos: .userInteractive)
    private let fileTypeHint: AudioFileTypeID
    private let callbackGuard = CallbackGuard()

    private var fileStream: AudioFileStreamID?
    private var audioQueue: AudioQueueRef?
    private var bufferPool: [AudioQueueBufferRef] = []
    private var availableBuffers: [AudioQueueBufferRef] = []
    private var pendingChunks: [PendingChunk] = []
    private var pendingHead = 0

    // Staging accumulator for compressed packets to avoid firing tiny 1-frame AudioQueue buffers.
    private var stagingData = Data()
    private var stagingDescs: [AudioStreamPacketDescription] = []
    private var isCompressed = true
    private var stagingThresholdBytes = 2048

    private var volume: Float
    private var isPaused = false
    private var inputFinished = false
    private var stopRequested = false
    private var queueStopCalled = false
    private var isRunning = false
    private var inFlightCount = 0

    private var _didStartPlaying = false
    private var _packetsEnqueued = 0
    private var finishContinuations: [CheckedContinuation<Void, Never>] = []

    public var didStartPlaying: Bool {
        ioQueue.sync { _didStartPlaying }
    }

    public var packetsEnqueued: Int {
        ioQueue.sync { _packetsEnqueued }
    }

    public static func fileTypeHint(forFormat format: String) -> AudioFileTypeID {
        switch format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mp3", "mpeg":
            return kAudioFileMP3Type
        case "wav", "wave":
            return kAudioFileWAVEType
        case "aac":
            return kAudioFileAAC_ADTSType
        case "flac":
            return kAudioFileFLACType
        default:
            return 0
        }
    }

    public init(fileTypeHint: AudioFileTypeID = kAudioFileMP3Type, volume: Float = 1.0) throws {
        self.fileTypeHint = fileTypeHint
        self.volume = min(1.0, max(0.0, volume))
        try openFileStream()
    }

    deinit {
        disposeSync()
    }

    /// Feeds raw audio bytes directly into AudioFileStream; playback starts automatically once ready.
    public func feed(_ data: Data, discontinuity: Bool = false) throws {
        guard !data.isEmpty else { return }
        var parseError: Error?
        ioQueue.sync {
            guard !stopRequested, !inputFinished, let stream = fileStream else { return }
            let flags: AudioFileStreamParseFlags = discontinuity ? .discontinuity : []
            let status = data.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return noErr }
                return AudioFileStreamParseBytes(stream, UInt32(raw.count), base, flags)
            }
            if status != noErr {
                parseError = StreamingAudioError.parseFailed(status)
            }
        }
        if let parseError {
            throw parseError
        }
    }

    /// Signals end-of-stream so queued audio drains cleanly to hardware completion.
    public func finishInput() {
        ioQueue.async { [weak self] in
            guard let self, !self.stopRequested else { return }
            self.inputFinished = true
            self.flushStagingLocked()
            self.drainPendingLocked()
            self.maybeStopQueueOrResumeLocked()
        }
    }

    /// Suspends until all fed audio finishes playing on hardware or `stopImmediately()` is called.
    public func waitUntilFinished() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                if self.stopRequested {
                    continuation.resume()
                    return
                }
                if self.inputFinished && !self.isRunning && self.pendingIsEmptyLocked() && self.inFlightCount == 0 {
                    continuation.resume()
                    return
                }
                self.finishContinuations.append(continuation)
            }
        }
    }

    public func pause() {
        ioQueue.async { [weak self] in
            guard let self, !self.stopRequested else { return }
            self.isPaused = true
            if let aq = self.audioQueue, self._didStartPlaying {
                AudioQueuePause(aq)
            }
        }
    }

    public func resume() {
        ioQueue.async { [weak self] in
            guard let self, !self.stopRequested else { return }
            self.isPaused = false
            if let aq = self.audioQueue {
                let status = AudioQueueStart(aq, nil)
                if status == noErr {
                    self._didStartPlaying = true
                    self.isRunning = true
                }
            }
        }
    }

    public func setVolume(_ newVolume: Float) {
        let clamped = min(1.0, max(0.0, newVolume))
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.volume = clamped
            if let aq = self.audioQueue {
                AudioQueueSetParameter(aq, kAudioQueueParam_Volume, clamped)
            }
        }
    }

    /// Immediately halts hardware output and disposes the AudioQueue & parser.
    public func stopImmediately() {
        disposeSync()
    }

    private func disposeSync() {
        callbackGuard.disposed.withLock { $0 = true }
        let continuations: [CheckedContinuation<Void, Never>] = ioQueue.sync {
            stopRequested = true
            let stream = fileStream
            fileStream = nil
            let aq = audioQueue
            audioQueue = nil
            bufferPool.removeAll()
            availableBuffers.removeAll()
            pendingChunks.removeAll()
            pendingHead = 0
            stagingData.removeAll()
            stagingDescs.removeAll()
            isRunning = false
            inFlightCount = 0

            if let aq {
                AudioQueueStop(aq, true)
                AudioQueueDispose(aq, true)
            }
            if let stream {
                AudioFileStreamClose(stream)
            }
            let pending = finishContinuations
            finishContinuations.removeAll()
            return pending
        }
        for cont in continuations {
            cont.resume()
        }
    }

    private func openFileStream() throws {
        var streamID: AudioFileStreamID?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioFileStreamOpen(
            context,
            Self.propertyListenerProc,
            Self.packetsProc,
            fileTypeHint,
            &streamID
        )
        guard status == noErr, let streamID else {
            throw StreamingAudioError.openStreamFailed(status)
        }
        self.fileStream = streamID
    }

    // MARK: - AudioFileStream Callbacks (called synchronously inside ioQueue.sync)

    private static let propertyListenerProc: AudioFileStream_PropertyListenerProc = {
        inClientData, inAudioFileStream, inPropertyID, _ in
        let player = Unmanaged<StreamingAudioPlayer>.fromOpaque(inClientData).takeUnretainedValue()
        player.handleStreamProperty(stream: inAudioFileStream, propertyID: inPropertyID)
    }

    private static let packetsProc: AudioFileStream_PacketsProc = {
        inClientData, inNumberBytes, inNumberPackets, inInputData, inPacketDescriptions in
        let player = Unmanaged<StreamingAudioPlayer>.fromOpaque(inClientData).takeUnretainedValue()
        player.handlePackets(
            numberBytes: Int(inNumberBytes),
            numberPackets: Int(inNumberPackets),
            inputData: inInputData,
            packetDescriptions: inPacketDescriptions
        )
    }

    private static let outputCallbackProc: AudioQueueOutputCallback = { inUserData, _, inBuffer in
        guard let inUserData else { return }
        let player = Unmanaged<StreamingAudioPlayer>.fromOpaque(inUserData).takeUnretainedValue()
        if player.callbackGuard.disposed.withLock({ $0 }) { return }
        player.ioQueue.async { [weak player] in
            guard let player, !player.stopRequested else { return }
            player.handleBufferFinished(inBuffer)
        }
    }

    private static let isRunningListenerProc: AudioQueuePropertyListenerProc = {
        inUserData, inAQ, inID in
        guard let inUserData, inID == kAudioQueueProperty_IsRunning else { return }
        let player = Unmanaged<StreamingAudioPlayer>.fromOpaque(inUserData).takeUnretainedValue()
        if player.callbackGuard.disposed.withLock({ $0 }) { return }
        var runningVal: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioQueueGetProperty(inAQ, kAudioQueueProperty_IsRunning, &runningVal, &size) == noErr else {
            return
        }
        player.ioQueue.async { [weak player] in
            guard let player, !player.stopRequested else { return }
            player.isRunning = (runningVal != 0)
            if !player.isRunning && player.inputFinished && player.pendingIsEmptyLocked() {
                player.resumeFinishContinuationsLocked()
            }
        }
    }

    private func handleStreamProperty(stream: AudioFileStreamID, propertyID: AudioFileStreamPropertyID) {
        guard !stopRequested, propertyID == kAudioFileStreamProperty_ReadyToProducePackets else { return }
        guard audioQueue == nil else { return }

        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let fmtStatus = AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_DataFormat, &size, &asbd)
        guard fmtStatus == noErr else { return }

        isCompressed = (asbd.mFormatID != kAudioFormatLinearPCM)
        stagingThresholdBytes = isCompressed ? 2048 : 8192

        var newQueue: AudioQueueRef?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let createStatus = AudioQueueNewOutput(
            &asbd,
            Self.outputCallbackProc,
            context,
            nil,
            nil,
            0,
            &newQueue
        )
        guard createStatus == noErr, let aq = newQueue else { return }

        // Forward magic cookie (required for AAC/FLAC/VBR MP3 in some cases).
        var cookieSize: UInt32 = 0
        var writable: DarwinBoolean = false
        if AudioFileStreamGetPropertyInfo(stream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, &writable) == noErr,
           cookieSize > 0 {
            let cookie = UnsafeMutableRawPointer.allocate(byteCount: Int(cookieSize), alignment: 16)
            defer { cookie.deallocate() }
            if AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, cookie) == noErr {
                AudioQueueSetProperty(aq, kAudioQueueProperty_MagicCookie, cookie, cookieSize)
            }
        }

        AudioQueueSetParameter(aq, kAudioQueueParam_Volume, volume)
        AudioQueueAddPropertyListener(aq, kAudioQueueProperty_IsRunning, Self.isRunningListenerProc, context)

        var upperPacketSize: UInt32 = 0
        var upSize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_PacketSizeUpperBound, &upSize, &upperPacketSize)
        let bufferCapacity = UInt32(max(Self.defaultBufferByteCapacity, Int(upperPacketSize) * 4))

        for _ in 0..<Self.bufferPoolCount {
            var buf: AudioQueueBufferRef?
            if AudioQueueAllocateBuffer(aq, bufferCapacity, &buf) == noErr, let buf {
                bufferPool.append(buf)
                availableBuffers.append(buf)
            }
        }

        audioQueue = aq
    }

    private func handlePackets(
        numberBytes: Int,
        numberPackets: Int,
        inputData: UnsafeRawPointer,
        packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard !stopRequested, numberBytes > 0 else { return }
        guard audioQueue != nil else { return }

        if isCompressed, let descs = packetDescriptions, numberPackets > 0 {
            for i in 0..<numberPackets {
                let d = descs[i]
                let pktLen = Int(d.mDataByteSize)
                let pktOffset = Int(d.mStartOffset)
                guard pktLen > 0, pktOffset >= 0, pktOffset + pktLen <= numberBytes else { continue }

                if stagingData.count + pktLen > Self.defaultBufferByteCapacity
                    || stagingDescs.count >= Self.maxPacketDescsPerBuffer {
                    flushStagingLocked()
                }
                let localOffset = Int64(stagingData.count)
                stagingData.append(inputData.advanced(by: pktOffset).assumingMemoryBound(to: UInt8.self), count: pktLen)
                stagingDescs.append(
                    AudioStreamPacketDescription(
                        mStartOffset: localOffset,
                        mVariableFramesInPacket: d.mVariableFramesInPacket,
                        mDataByteSize: d.mDataByteSize
                    )
                )
                // Flush immediately for the very first packets so audio starts with minimal latency.
                if !_didStartPlaying && stagingDescs.count >= 2 {
                    flushStagingLocked()
                } else if stagingData.count >= stagingThresholdBytes {
                    flushStagingLocked()
                }
            }
        } else {
            // Uncompressed PCM (WAV)
            var offset = 0
            while offset < numberBytes {
                let space = Self.defaultBufferByteCapacity - stagingData.count
                let take = min(space, numberBytes - offset)
                stagingData.append(inputData.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: take)
                offset += take
                if !_didStartPlaying && stagingData.count >= 2048 {
                    flushStagingLocked()
                } else if stagingData.count >= stagingThresholdBytes {
                    flushStagingLocked()
                }
            }
        }

        drainPendingLocked()
    }

    private func flushStagingLocked() {
        guard !stagingData.isEmpty else { return }
        let chunk = PendingChunk(
            data: stagingData,
            packetDescs: stagingDescs.isEmpty ? nil : stagingDescs
        )
        stagingData = Data()
        stagingDescs.removeAll(keepingCapacity: true)
        pendingChunks.append(chunk)
    }

    private func drainPendingLocked() {
        guard let aq = audioQueue else { return }
        while !availableBuffers.isEmpty && !pendingIsEmptyLocked() {
            let chunk = popPendingLocked()
            let buf = availableBuffers.removeLast()
            let copyCount = min(chunk.data.count, Int(buf.pointee.mAudioDataBytesCapacity))
            guard copyCount > 0 else {
                availableBuffers.append(buf)
                continue
            }
            chunk.data.withUnsafeBytes { raw in
                if let src = raw.baseAddress {
                    memcpy(buf.pointee.mAudioData, src, copyCount)
                }
            }
            buf.pointee.mAudioDataByteSize = UInt32(copyCount)

            let enqueueStatus: OSStatus
            if let descs = chunk.packetDescs, !descs.isEmpty {
                enqueueStatus = descs.withUnsafeBufferPointer { descBuf in
                    AudioQueueEnqueueBuffer(aq, buf, UInt32(descBuf.count), descBuf.baseAddress)
                }
                _packetsEnqueued += descs.count
            } else {
                enqueueStatus = AudioQueueEnqueueBuffer(aq, buf, 0, nil)
                _packetsEnqueued += 1
            }

            if enqueueStatus == noErr {
                inFlightCount += 1
                if !_didStartPlaying && !isPaused {
                    let startStatus = AudioQueueStart(aq, nil)
                    if startStatus == noErr {
                        _didStartPlaying = true
                        isRunning = true
                    }
                }
            } else {
                availableBuffers.append(buf)
            }
        }
    }

    private func handleBufferFinished(_ buffer: AudioQueueBufferRef) {
        inFlightCount = max(0, inFlightCount - 1)
        availableBuffers.append(buffer)
        drainPendingLocked()
        maybeStopQueueOrResumeLocked()
    }

    private func maybeStopQueueOrResumeLocked() {
        guard inputFinished else { return }
        if !pendingIsEmptyLocked() { return }
        guard let aq = audioQueue else {
            resumeFinishContinuationsLocked()
            return
        }
        if !_didStartPlaying {
            if isPaused {
                // Wait for resume() or stopImmediately().
                return
            }
            resumeFinishContinuationsLocked()
            return
        }
        if !queueStopCalled {
            queueStopCalled = true
            AudioQueueStop(aq, false)
        }
        if !isRunning && inFlightCount == 0 {
            resumeFinishContinuationsLocked()
        }
    }

    @inline(__always)
    private func pendingIsEmptyLocked() -> Bool {
        pendingHead >= pendingChunks.count
    }

    @inline(__always)
    private func popPendingLocked() -> PendingChunk {
        let item = pendingChunks[pendingHead]
        pendingHead += 1
        if pendingHead == pendingChunks.count {
            pendingChunks.removeAll(keepingCapacity: true)
            pendingHead = 0
        } else if pendingHead >= 32 {
            pendingChunks.removeFirst(pendingHead)
            pendingHead = 0
        }
        return item
    }

    private func resumeFinishContinuationsLocked() {
        let continuations = finishContinuations
        finishContinuations.removeAll()
        for cont in continuations {
            cont.resume()
        }
    }
}
