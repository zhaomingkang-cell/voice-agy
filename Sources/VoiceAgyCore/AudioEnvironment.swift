import AppKit
import CoreAudio
import Foundation
import os

public struct AudioEnvironmentSnapshot: Equatable, Sendable {
    public let headphonesConnected: Bool
    public let microphoneInUse: Bool
    public let targetAppFrontmost: Bool
    public let frontmostBundleID: String?

    public init(
        headphonesConnected: Bool,
        microphoneInUse: Bool,
        targetAppFrontmost: Bool,
        frontmostBundleID: String? = nil
    ) {
        self.headphonesConnected = headphonesConnected
        self.microphoneInUse = microphoneInUse
        self.targetAppFrontmost = targetAppFrontmost
        self.frontmostBundleID = frontmostBundleID
    }
}

public enum SceneDecision: Equatable, Sendable {
    case speakAndBanner
    case bannerOnly(reason: String)
    case silent(reason: String)
}

public enum ScenePolicyEvaluator {
    public static func evaluate(
        snapshot: AudioEnvironmentSnapshot,
        config: VoiceConfig,
        bypassDND: Bool = false
    ) -> SceneDecision {
        if bypassDND {
            return .speakAndBanner
        }

        if config.muteDuringMeeting && snapshot.microphoneInUse {
            let reason = "会议/麦克风占用中"
            return config.bannerEnabled ? .bannerOnly(reason: reason) : .silent(reason: reason)
        }

        if config.headphonesOnly && !snapshot.headphonesConnected {
            let reason = "未连接耳机"
            return config.bannerEnabled ? .bannerOnly(reason: reason) : .silent(reason: reason)
        }

        if snapshot.targetAppFrontmost {
            let reason = "Antigravity 在前台"
            switch config.foregroundPolicy {
            case .alwaysSpeak:
                return .speakAndBanner
            case .bannerOnly:
                return config.bannerEnabled ? .bannerOnly(reason: reason) : .silent(reason: reason)
            case .silent:
                return .silent(reason: reason)
            }
        }

        return .speakAndBanner
    }
}

/// Event-driven audio & foreground monitor backed by CoreAudio property listeners and NSWorkspace notifications.
/// Hot-path `currentSnapshot(targetBundleIDs:)` is a ~10ns lock-protected memory read with zero Mach RPCs.
public final class AudioEnvironmentMonitor: @unchecked Sendable {
    private struct CachedState {
        var headphonesConnected: Bool = false
        var microphoneInUse: Bool = false
        var frontmostBundleID: String?
    }

    private let state = OSAllocatedUnfairLock<CachedState>(initialState: CachedState())
    private let listenerQueue = DispatchQueue(label: "com.voice-agy.audio-monitor", qos: .utility)

    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var outputDataSourceListener: AudioObjectPropertyListenerBlock?
    private var observedOutputDevice: AudioDeviceID = kAudioObjectUnknown
    private var inputDeviceListeners: [(AudioDeviceID, AudioObjectPropertyScope, AudioObjectPropertyListenerBlock)] = []
    private var workspaceObserver: NSObjectProtocol?
    private var started = false

    public init() {}

    deinit {
        stop()
    }

    public func start() {
        listenerQueue.sync {
            guard !started else { return }
            started = true
            refreshHeadphonesLocked()
            refreshMicrophoneLocked()
            attachSystemListenersLocked()
            reattachDeviceListenersLocked()
        }

        // Initialize & observe frontmost application on main thread.
        let initialFront = AudioEnvironmentDetector.frontmostBundleIdentifier()
        state.withLock { $0.frontmostBundleID = initialFront }

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            self?.state.withLock { $0.frontmostBundleID = bundleID }
        }
    }

    public func stop() {
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
        listenerQueue.sync {
            guard started else { return }
            started = false
            detachAllListenersLocked()
        }
    }

    /// Reads cached audio/foreground snapshot in ~10ns with zero IPC/RPC overhead.
    @inline(__always)
    public func currentSnapshot(targetBundleIDs: [String]) -> AudioEnvironmentSnapshot {
        let s = state.withLock { $0 }
        let isFrontmost: Bool
        if let frontID = s.frontmostBundleID {
            isFrontmost = targetBundleIDs.contains { $0.caseInsensitiveCompare(frontID) == .orderedSame }
        } else {
            isFrontmost = false
        }
        return AudioEnvironmentSnapshot(
            headphonesConnected: s.headphonesConnected,
            microphoneInUse: s.microphoneInUse,
            targetAppFrontmost: isFrontmost,
            frontmostBundleID: s.frontmostBundleID
        )
    }

    private func refreshHeadphonesLocked() {
        let connected = AudioEnvironmentDetector.isHeadphonesConnected()
        state.withLock { $0.headphonesConnected = connected }
    }

    private func refreshMicrophoneLocked() {
        let inUse = AudioEnvironmentDetector.isMicrophoneInUse()
        state.withLock { $0.microphoneInUse = inUse }
    }

    private func attachSystemListenersLocked() {
        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let outBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.refreshHeadphonesLocked()
            self.reattachOutputDataSourceListenerLocked()
        }
        defaultOutputListener = outBlock
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddr,
            listenerQueue,
            outBlock
        )

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.refreshHeadphonesLocked()
            self.refreshMicrophoneLocked()
            self.reattachDeviceListenersLocked()
        }
        devicesListener = devBlock
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            listenerQueue,
            devBlock
        )
    }

    private func reattachDeviceListenersLocked() {
        reattachOutputDataSourceListenerLocked()

        // Detach old input listeners
        for (dev, scope, block) in inputDeviceListeners {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &addr, listenerQueue, block)
        }
        inputDeviceListeners.removeAll(keepingCapacity: true)

        for device in AudioEnvironmentDetector.allAudioDeviceIDs() {
            let inputChannels = AudioEnvironmentDetector.channelCount(of: device, scope: kAudioDevicePropertyScopeInput)
            guard inputChannels > 0 else { continue }
            let outputChannels = AudioEnvironmentDetector.channelCount(of: device, scope: kAudioDevicePropertyScopeOutput)
            let scope = (outputChannels == 0) ? kAudioObjectPropertyScopeGlobal : kAudioDevicePropertyScopeInput

            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.refreshMicrophoneLocked()
            }
            if AudioObjectAddPropertyListenerBlock(device, &addr, listenerQueue, block) == noErr {
                inputDeviceListeners.append((device, scope, block))
            }
        }
    }

    private func reattachOutputDataSourceListenerLocked() {
        if observedOutputDevice != kAudioObjectUnknown, let oldBlock = outputDataSourceListener {
            var oldAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(observedOutputDevice, &oldAddr, listenerQueue, oldBlock)
            observedOutputDevice = kAudioObjectUnknown
            outputDataSourceListener = nil
        }

        guard let outDev = AudioEnvironmentDetector.defaultOutputDeviceID() else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshHeadphonesLocked()
        }
        if AudioObjectAddPropertyListenerBlock(outDev, &addr, listenerQueue, block) == noErr {
            observedOutputDevice = outDev
            outputDataSourceListener = block
        }
    }

    private func detachAllListenersLocked() {
        if let outBlock = defaultOutputListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, listenerQueue, outBlock)
            defaultOutputListener = nil
        }
        if let devBlock = devicesListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, listenerQueue, devBlock)
            devicesListener = nil
        }
        if observedOutputDevice != kAudioObjectUnknown, let oldBlock = outputDataSourceListener {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(observedOutputDevice, &addr, listenerQueue, oldBlock)
            observedOutputDevice = kAudioObjectUnknown
            outputDataSourceListener = nil
        }
        for (dev, scope, block) in inputDeviceListeners {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(dev, &addr, listenerQueue, block)
        }
        inputDeviceListeners.removeAll()
    }
}

public enum AudioEnvironmentDetector {
    private static let headphoneDataSourceID: UInt32 = 0x6864706E // 'hdpn'

    public static func currentSnapshot(targetBundleIDs: [String]) -> AudioEnvironmentSnapshot {
        let frontID = frontmostBundleIdentifier()
        let isFrontmost: Bool
        if let frontID {
            isFrontmost = targetBundleIDs.contains { $0.caseInsensitiveCompare(frontID) == .orderedSame }
        } else {
            isFrontmost = false
        }
        return AudioEnvironmentSnapshot(
            headphonesConnected: isHeadphonesConnected(),
            microphoneInUse: isMicrophoneInUse(),
            targetAppFrontmost: isFrontmost,
            frontmostBundleID: frontID
        )
    }

    public static func frontmostBundleIdentifier() -> String? {
        if Thread.isMainThread {
            return NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
        return DispatchQueue.main.sync {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        }
    }

    public static func isHeadphonesConnected() -> Bool {
        guard let outputDevice = defaultOutputDeviceID(),
              let transport = transportType(of: outputDevice) else {
            return false
        }

        let name = (deviceName(of: outputDevice) ?? "").lowercased()

        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            if name.contains("speaker") || name.contains("homepod") || name.contains("soundbar") {
                return false
            }
            return true

        case kAudioDeviceTransportTypeBuiltIn:
            guard let source = outputDataSource(of: outputDevice) else {
                return false
            }
            return source == headphoneDataSourceID

        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt:
            let nonHeadphoneKeywords = ["monitor", "display", "speaker", "soundbar", "tv", "hdmi"]
            if nonHeadphoneKeywords.contains(where: { name.contains($0) }) {
                return false
            }
            let headphoneKeywords = [
                "headphone", "headset", "earphone", "earbud", "buds",
                "airpods", "dac", "amp", "audio interface", "usb audio",
                "sony", "bose", "sennheiser", "beyerdynamic", "jabra", "hyperx",
                "耳机", "耳麦",
            ]
            return headphoneKeywords.contains(where: { name.contains($0) })

        default:
            return false
        }
    }

    public static func isMicrophoneInUse() -> Bool {
        for device in allAudioDeviceIDs() {
            let inputChannels = channelCount(of: device, scope: kAudioDevicePropertyScopeInput)
            guard inputChannels > 0 else { continue }

            if let runningInput = isDeviceRunningSomewhere(device, scope: kAudioDevicePropertyScopeInput) {
                if runningInput { return true }
                continue
            }

            let outputChannels = channelCount(of: device, scope: kAudioDevicePropertyScopeOutput)
            if outputChannels == 0,
               let runningGlobal = isDeviceRunningSomewhere(device, scope: kAudioObjectPropertyScopeGlobal),
               runningGlobal {
                return true
            }
        }
        return false
    }

    // MARK: - CoreAudio Helpers

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    static func allAudioDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return []
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        let status = devices.withUnsafeMutableBufferPointer { buf in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &size,
                buf.baseAddress!
            )
        }
        guard status == noErr else { return [] }
        return devices.filter { $0 != kAudioObjectUnknown }
    }

    private static func transportType(of deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        return status == noErr ? transport : nil
    }

    private static func outputDataSource(of deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var source: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &source)
        return status == noErr ? source : nil
    }

    private static func deviceName(of deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &name)
        guard status == noErr, let cfName = name?.takeRetainedValue() else { return nil }
        return cfName as String
    }

    static func channelCount(of deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioBufferList>.size else {
            return 0
        }

        // Stack allocation avoids heap malloc/free for common AudioBufferLists (<= 512 bytes).
        if size <= 512 {
            return withUnsafeTemporaryAllocation(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment) { rawBuf in
                guard let base = rawBuf.baseAddress,
                      AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, base) == noErr else {
                    return 0
                }
                let bufferList = base.assumingMemoryBound(to: AudioBufferList.self)
                return UnsafeMutableAudioBufferListPointer(bufferList).reduce(0) { $0 + Int($1.mNumberChannels) }
            }
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawPtr.deallocate() }

        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawPtr) == noErr else {
            return 0
        }

        let bufferList = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        return UnsafeMutableAudioBufferListPointer(bufferList).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &running)
        guard status == noErr else { return nil }
        return running != 0
    }
}
