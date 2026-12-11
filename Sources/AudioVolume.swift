// Active Speaker & volume: CoreAudio for native-volume outputs, DDC/CI
// (VCP 0x62) for fixed-volume HDMI/DP outputs paired to one display.
import CoreAudio
import Foundation

struct AudioOutputInfo: Equatable {
    let deviceID: AudioDeviceID, uid: String, name: String, transport: String?
    let outputChannels: Int, hasNativeVolume: Bool, isDefault: Bool
}

enum SpeakerVolumeBackend: Equatable {
    case coreAudio(deviceID: AudioDeviceID)
    case ddc(serial: String)
    case unavailable(reason: String)
}

struct SpeakerRow: Equatable {
    let output: AudioOutputInfo, label: String, backend: SpeakerVolumeBackend
}

struct VolumeLevel: Equatable {
    let percent: Int
    let isMuted: Bool
    let ddcMax: UInt16?

    init(percent: Int, isMuted: Bool, ddcMax: UInt16? = nil) {
        self.percent = min(100, max(0, percent))
        self.isMuted = isMuted
        self.ddcMax = ddcMax
    }

    static func fromDDC(_ volume: DisplayVolume) -> VolumeLevel? {
        guard volume.max > 0 else { return nil }
        let percent = Int((Double(volume.current) / Double(volume.max) * 100).rounded())
        return VolumeLevel(percent: percent, isMuted: volume.current == 0, ddcMax: volume.max)
    }
}

struct AudioControlState: Equatable {
    var speakers: [SpeakerRow] = []
    var active: SpeakerRow? = nil
    var level: VolumeLevel? = nil
    var mutedRestorePercent: Int? = nil
    var busy: Bool = false
    var error: String? = nil
}

enum SpeakerResolver {

    static func resolveBackend(for output: AudioOutputInfo, displays: [DisplayIdentity]) -> SpeakerVolumeBackend {
        if output.hasNativeVolume { return .coreAudio(deviceID: output.deviceID) }
        let transport = norm(output.transport)
        guard transport == "hdmi" || transport == "displayport" else {
            return .unavailable(reason: "Device has no volume control")
        }
        // Exact audioUID across ALL displays first: >1 is ambiguous, and a sole
        // builtin/serial-less match is terminal — never fall through to the
        // vendor/product guess, which could pick the wrong twin monitor.
        let target = norm(output.uid)
        if !target.isEmpty {
            let exact = displays.filter { norm($0.audioUID) == target }
            if exact.count > 1 { return .unavailable(reason: "Multiple displays match this audio output") }
            if exact.count == 1 {
                let serial = trimmed(exact[0].serial)
                guard !exact[0].builtin, !serial.isEmpty else {
                    return .unavailable(reason: "Display has no EDID serial for DDC volume")
                }
                return .ddc(serial: serial)
            }
        }
        let writable = displays.filter { !$0.builtin && !trimmed($0.serial).isEmpty && norm($0.audioUID).isEmpty }
        if let parsed = parseVendorProduct(fromAudioUID: output.uid) {
            let matches = writable.filter { $0.vendorID == parsed.vendorID && $0.productID == parsed.productID }
            if matches.count == 1 { return .ddc(serial: trimmed(matches[0].serial)) }
            if matches.count > 1 { return .unavailable(reason: "Multiple displays match this audio output") }
        }
        return .unavailable(reason: "Display could not be matched for DDC volume")
    }

    // First 8 hex chars (dashes stripped): bytes 0..1 BE vendorID, 2..3 LE productID.
    static func parseVendorProduct(fromAudioUID uid: String) -> (vendorID: Int, productID: Int)? {
        let hex = uid.replacingOccurrences(of: "-", with: "")
        guard hex.count >= 8 else { return nil }
        let first4 = String(hex.prefix(4)), next4 = String(hex.dropFirst(4).prefix(4))
        guard let vendor = UInt16(first4, radix: 16), let productLE = UInt16(next4, radix: 16) else { return nil }
        return (Int(vendor), Int(productLE.byteSwapped))
    }

    static func buildSpeakers(
        outputs: [AudioOutputInfo],
        displays: [DisplayIdentity],
        customNames: [String: String] = [:],
        cachedNames: [String: String] = [:]
    ) -> [SpeakerRow] {
        let eligible = outputs.filter { $0.outputChannels > 0 }
        var rows: [SpeakerRow] = []
        var baseNames: [String] = []
        for output in eligible {
            let backend = resolveBackend(for: output, displays: displays)
            // DDC rows use the display's friendly name; others keep the output name.
            let base: String
            if case .ddc(let serial) = backend {
                base = Config.friendlyName(for: DeviceIdentifier.display(serial: serial),
                                           productName: output.name,
                                           cachedNames: cachedNames, customNames: customNames)
            } else { base = output.name }
            baseNames.append(base)
            rows.append(SpeakerRow(output: output, label: base, backend: backend))
        }
        // Disambiguate duplicate base names with the transport, then #N by uid.
        var labels = baseNames
        var counts: [String: Int] = [:]
        for base in baseNames { counts[base.lowercased(), default: 0] += 1 }
        for i in labels.indices where (counts[baseNames[i].lowercased()] ?? 0) > 1 {
            if let suffix = transportSuffix(rows[i].output.transport) {
                labels[i] = "\(baseNames[i]) · \(suffix)"
            }
        }
        var labelCounts: [String: Int] = [:]
        for label in labels { labelCounts[label.lowercased(), default: 0] += 1 }
        let colliding = Set(labelCounts.filter { $0.value > 1 }.keys)
        if !colliding.isEmpty {
            var seen: [String: Int] = [:]
            for index in rows.indices.sorted(by: { rows[$0].output.uid < rows[$1].output.uid })
            where colliding.contains(labels[index].lowercased()) {
                let key = labels[index].lowercased()
                seen[key, default: 0] += 1
                labels[index] += " #\(seen[key]!)"
            }
        }
        rows = zip(rows, labels).map { SpeakerRow(output: $0.output, label: $1, backend: $0.backend) }
        return rows.sorted {
            if $0.output.isDefault != $1.output.isDefault { return $0.output.isDefault }
            let byLabel = $0.label.lowercased().compare($1.label.lowercased())
            return byLabel != .orderedSame ? byLabel == .orderedAscending : $0.output.uid < $1.output.uid
        }
    }

    private static func norm(_ s: String?) -> String { trimmed(s).lowercased() }

    // Serials are case-sensitive device keys: trim only, never merge cases.
    private static func trimmed(_ s: String?) -> String {
        (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func transportSuffix(_ transport: String?) -> String? {
        switch norm(transport) {
        case "hdmi": return "HDMI"
        case "displayport": return "USB-C"
        case "": return nil
        default: return (transport ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // Balance-preserving scale: scale both channels so max(newL, newR) == target.
    static func scaledChannelVolumes(current: (Float32, Float32), target: Float32) -> (Float32, Float32) {
        let target = min(1, max(0, target))
        let peak = max(current.0, current.1)
        guard peak > 0.0001 else { return (target, target) }
        let scale = target / peak
        return (min(1, max(0, current.0 * scale)), min(1, max(0, current.1 * scale)))
    }
}

enum CoreAudioSystem {

    static func listOutputs() -> [AudioOutputInfo] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let defaultID = deviceIDProperty(kAudioHardwarePropertyDefaultOutputDevice, system) else { return [] }
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            let channels = channelCount(id)
            guard channels > 0, let uid = stringProperty(id, kAudioDevicePropertyDeviceUID) else { return nil }
            return AudioOutputInfo(deviceID: id, uid: uid,
                                   name: stringProperty(id, kAudioObjectPropertyName) ?? uid,
                                   transport: transportName(id), outputChannels: channels,
                                   hasNativeVolume: hasNativeVolume(id), isDefault: id == defaultID)
        }
    }

    @discardableResult
    static func setDefaultOutput(_ deviceID: AudioDeviceID) -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var id = deviceID
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var main = address(kAudioHardwarePropertyDefaultOutputDevice)
        return AudioObjectSetPropertyData(system, &main, 0, nil, size, &id) == noErr
    }

    static func readVolume(_ deviceID: AudioDeviceID) -> VolumeLevel? {
        let scalar: Float32
        if let main: Float32 = getFloat(deviceID, kAudioDevicePropertyVolumeScalar, element: kAudioObjectPropertyElementMain) {
            scalar = main
        } else if let left: Float32 = getFloat(deviceID, kAudioDevicePropertyVolumeScalar, element: 1),
                  let right: Float32 = getFloat(deviceID, kAudioDevicePropertyVolumeScalar, element: 2) {
            scalar = max(left, right)
        } else if let left: Float32 = getFloat(deviceID, kAudioDevicePropertyVolumeScalar, element: 1) {
            scalar = left
        } else { return nil }
        var muted = scalar == 0
        if let value = getUInt(deviceID, kAudioDevicePropertyMute, element: kAudioObjectPropertyElementMain) {
            muted = value != 0
        } else {
            // Channel-only mute: muted only when every settable channel is muted.
            let channels = [1, 2].compactMap { element -> UInt32? in
                getUInt(deviceID, kAudioDevicePropertyMute, element: AudioObjectPropertyElement(element))
            }
            if !channels.isEmpty { muted = channels.allSatisfy { $0 != 0 } }
        }
        return VolumeLevel(percent: Int((scalar * 100).rounded()), isMuted: muted)
    }

    static func setVolume(_ deviceID: AudioDeviceID, percent: Int) -> VolumeLevel? {
        let target = Float32(min(100, max(0, percent))) / 100
        if percent > 0 { writeMute(deviceID, 0) }
        if isSettable(deviceID, kAudioDevicePropertyVolumeScalar, element: kAudioObjectPropertyElementMain) {
            _ = set(deviceID, kAudioDevicePropertyVolumeScalar, element: kAudioObjectPropertyElementMain, target)
        } else if isSettable(deviceID, kAudioDevicePropertyVolumeScalar, element: 1),
                  isSettable(deviceID, kAudioDevicePropertyVolumeScalar, element: 2),
                  let left: Float32 = getFloat(deviceID, kAudioDevicePropertyVolumeScalar, element: 1),
                  let right: Float32 = getFloat(deviceID, kAudioDevicePropertyVolumeScalar, element: 2) {
            let scaled = SpeakerResolver.scaledChannelVolumes(current: (left, right), target: target)
            _ = set(deviceID, kAudioDevicePropertyVolumeScalar, element: 1, scaled.0)
            _ = set(deviceID, kAudioDevicePropertyVolumeScalar, element: 2, scaled.1)
        }
        return readVolume(deviceID)
    }

    static func setMute(_ deviceID: AudioDeviceID, muted: Bool) -> VolumeLevel? {
        writeMute(deviceID, muted ? 1 : 0)
        return readVolume(deviceID)
    }

    // Main element first; channel-only devices get BOTH settable channels.
    @discardableResult
    static func writeMute(_ deviceID: AudioDeviceID, _ value: UInt32) -> Bool {
        if isSettable(deviceID, kAudioDevicePropertyMute, element: kAudioObjectPropertyElementMain),
           set(deviceID, kAudioDevicePropertyMute, element: kAudioObjectPropertyElementMain, value) {
            return true
        }
        var wrote = false
        for element in [AudioObjectPropertyElement(1), AudioObjectPropertyElement(2)] {
            guard isSettable(deviceID, kAudioDevicePropertyMute, element: element) else { continue }
            wrote = set(deviceID, kAudioDevicePropertyMute, element: element, value) || wrote
        }
        return wrote
    }

    private static func hasNativeVolume(_ deviceID: AudioDeviceID) -> Bool {
        isSettable(deviceID, kAudioDevicePropertyVolumeScalar, element: kAudioObjectPropertyElementMain)
            || (isSettable(deviceID, kAudioDevicePropertyVolumeScalar, element: 1)
                && isSettable(deviceID, kAudioDevicePropertyVolumeScalar, element: 2))
    }

    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func isSettable(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement) -> Bool {
        var addr = address(selector, scope: kAudioObjectPropertyScopeOutput, element: element)
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(id, &addr, &settable) == noErr && settable.boolValue
    }

    private static func getFloat(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement) -> Float32? {
        var addr = address(selector, scope: kAudioObjectPropertyScopeOutput, element: element)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func getUInt(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput,
                                element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> UInt32? {
        var addr = address(selector, scope: scope, element: element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func set<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement, _ value: T) -> Bool {
        var addr = address(selector, scope: kAudioObjectPropertyScopeOutput, element: element)
        var data = value
        return withUnsafeBytes(of: &data) {
            AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<T>.size), $0.baseAddress!) == noErr
        }
    }

    private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func deviceIDProperty(_ selector: AudioObjectPropertySelector, _ object: AudioObjectID) -> AudioDeviceID? {
        let value: AudioDeviceID? = getUInt(object, selector, scope: kAudioObjectPropertyScopeGlobal)
        guard let value, value != 0 else { return nil }
        return value
    }

    private static func transportName(_ id: AudioObjectID) -> String? {
        var addr = address(kAudioDevicePropertyTransportType)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr else { return nil }
        let table: [UInt32: String] = [
            kAudioDeviceTransportTypeHDMI: "HDMI", kAudioDeviceTransportTypeDisplayPort: "DisplayPort",
            kAudioDeviceTransportTypeBuiltIn: "Built-in", kAudioDeviceTransportTypeUSB: "USB",
            kAudioDeviceTransportTypeBluetooth: "Bluetooth", kAudioDeviceTransportTypeBluetoothLE: "Bluetooth",
            kAudioDeviceTransportTypeVirtual: "Virtual", kAudioDeviceTransportTypeAirPlay: "AirPlay",
            kAudioDeviceTransportTypeThunderbolt: "Thunderbolt",
        ]
        return table[value]
    }

    private static func channelCount(_ id: AudioObjectID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

// All state and pending writes are serialized on `queue`; writes are
// gesture-bound to a speaker UID and revalidated against the live default
// output immediately before executing.
final class AudioVolumeController {

    private let listOutputs: () -> [AudioOutputInfo], selectOutput: (AudioDeviceID) -> Bool
    private let displays: () throws -> [DisplayIdentity]
    private let readCoreAudioVolume: (AudioDeviceID) -> VolumeLevel?
    private let setCoreAudioVolume: (AudioDeviceID, Int) -> VolumeLevel?
    private let setCoreAudioMute: (AudioDeviceID, Bool) -> VolumeLevel?
    private let readDDCVolume: (String) throws -> DisplayVolume, setDDCVolume: (String, UInt16) throws -> DisplayVolume
    private let queue: DispatchQueue, onStateChange: (AudioControlState) -> Void
    private let nameLock = NSLock()
    private var nameMaps: (custom: [String: String], cached: [String: String])?
    private let listenerLock = NSLock()
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var state = AudioControlState()
    private var pendingDDC: (uid: String, serial: String, percent: Int, maxValue: UInt16?)?
    private var ddcWriteScheduled = false
    // Pushed from the main thread so refresh never reads config off-main.
    func updateNameMaps(customNames: [String: String], cachedNames: [String: String]) {
        nameLock.lock(); nameMaps = (customNames, cachedNames); nameLock.unlock()
    }

    private func currentNameMaps() -> (custom: [String: String], cached: [String: String]) {
        nameLock.lock(); defer { nameLock.unlock() }
        return nameMaps ?? ([:], [:])
    }

    init(
        listOutputs: @escaping () -> [AudioOutputInfo] = { CoreAudioSystem.listOutputs() },
        selectOutput: @escaping (AudioDeviceID) -> Bool = { CoreAudioSystem.setDefaultOutput($0) },
        displays: @escaping () throws -> [DisplayIdentity],
        readCoreAudioVolume: @escaping (AudioDeviceID) -> VolumeLevel? = { CoreAudioSystem.readVolume($0) },
        setCoreAudioVolume: @escaping (AudioDeviceID, Int) -> VolumeLevel? = { CoreAudioSystem.setVolume($0, percent: $1) },
        setCoreAudioMute: @escaping (AudioDeviceID, Bool) -> VolumeLevel? = { CoreAudioSystem.setMute($0, muted: $1) },
        readDDCVolume: @escaping (String) throws -> DisplayVolume,
        setDDCVolume: @escaping (String, UInt16) throws -> DisplayVolume,
        queue: DispatchQueue = DispatchQueue(label: "switchwatch.audio"),
        onStateChange: @escaping (AudioControlState) -> Void = { _ in }
    ) {
        self.listOutputs = listOutputs
        self.selectOutput = selectOutput
        self.displays = displays
        self.readCoreAudioVolume = readCoreAudioVolume
        self.setCoreAudioVolume = setCoreAudioVolume
        self.setCoreAudioMute = setCoreAudioMute
        self.readDDCVolume = readDDCVolume
        self.setDDCVolume = setDDCVolume
        self.queue = queue
        self.onStateChange = onStateChange
    }

    deinit { stopObserving() }

    // Listener registration/removal is guarded by listenerLock, not queue.sync,
    // so stopObserving()/deinit never block on a slow DDC child nor deadlock
    // when called from the queue itself.
    func startObserving() {
        listenerLock.lock(); defer { listenerLock.unlock() }
        guard listeners.isEmpty else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var addr = AudioObjectPropertyAddress(mSelector: selector,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }
            if AudioObjectAddPropertyListenerBlock(system, &addr, queue, block) == noErr {
                listeners.append((addr, block))
            }
        }
    }

    func stopObserving() {
        listenerLock.lock()
        let pending = listeners
        listeners.removeAll()
        listenerLock.unlock()
        let system = AudioObjectID(kAudioObjectSystemObject)
        for (addr, block) in pending {
            var copy = addr
            AudioObjectRemovePropertyListenerBlock(system, &copy, queue, block)
        }
    }

    func refresh() { queue.async { self.refreshOnQueue() } }

    func selectSpeaker(uid: String) {
        queue.async {
            self.pendingDDC = nil
            guard let row = self.state.speakers.first(where: { $0.output.uid == uid }) else { return }
            guard self.selectOutput(row.output.deviceID) else {
                self.state.error = "Could not switch the active speaker"
                self.emit()
                return
            }
            self.refreshOnQueue()
        }
    }

    func requestVolume(percent: Int, forSpeakerUID uid: String) {
        let clamped = min(100, max(0, percent))
        queue.async {
            guard let active = self.state.active, active.output.uid == uid else { return }
            switch active.backend {
            case .coreAudio(let deviceID):
                guard let live = self.liveDefault(), live.uid == uid, live.deviceID == deviceID else {
                    self.refreshOnQueue(); return
                }
                self.state.busy = true
                if let level = self.setCoreAudioVolume(deviceID, clamped) { self.state.level = level }
                self.state.busy = false
                self.emit()
            case .ddc(let serial):
                self.pendingDDC = (uid, serial, clamped, self.state.level?.ddcMax)
                self.state.busy = true
                self.emit()
                self.scheduleDDCWriteIfNeeded()
            case .unavailable(let reason):
                self.state.error = reason
                self.emit()
            }
        }
    }

    func toggleMute(forSpeakerUID uid: String) {
        queue.async {
            guard let active = self.state.active, active.output.uid == uid else { return }
            switch active.backend {
            case .coreAudio(let deviceID):
                // Read current state first (slow), then validate the live target
                // immediately before each write.
                guard let level = self.readCoreAudioVolume(deviceID) else {
                    self.refreshOnQueue(); return
                }
                self.state.level = level
                func stillTarget() -> Bool {
                    guard let live = self.liveDefault() else { return false }
                    return live.uid == uid && live.deviceID == deviceID
                }
                guard stillTarget() else { self.refreshOnQueue(); return }
                if level.isMuted {
                    let restore = self.state.mutedRestorePercent ?? 50
                    self.state.mutedRestorePercent = nil
                    if let result = self.setCoreAudioMute(deviceID, false), !result.isMuted, result.percent > 0 {
                        self.state.level = result
                    } else if stillTarget(), let result = self.setCoreAudioVolume(deviceID, restore) {
                        self.state.level = result
                    } else { self.refreshOnQueue(); return }
                } else {
                    self.state.mutedRestorePercent = level.percent
                    if let result = self.setCoreAudioMute(deviceID, true), result.isMuted {
                        self.state.level = result
                    } else if stillTarget(), let result = self.setCoreAudioVolume(deviceID, 0) {
                        self.state.level = result
                    } else { self.refreshOnQueue(); return }
                }
                self.emit()
            case .ddc(let serial):
                guard let level = self.state.level else { return }
                let percent: Int
                if level.percent > 0 {
                    self.state.mutedRestorePercent = level.percent
                    percent = 0
                } else {
                    percent = self.state.mutedRestorePercent ?? 50
                    self.state.mutedRestorePercent = nil
                }
                self.pendingDDC = (uid, serial, percent, self.state.level?.ddcMax)
                self.state.busy = true
                self.emit()
                self.scheduleDDCWriteIfNeeded()
            case .unavailable(let reason):
                self.state.error = reason
                self.emit()
            }
        }
    }

    // Internals (on queue)
    private func emit() { onStateChange(state) }

    private func liveDefault() -> AudioOutputInfo? {
        listOutputs().first(where: { $0.isDefault })
    }

    private func refreshOnQueue() {
        let previousUID = state.active?.output.uid
        var allDisplays: [DisplayIdentity] = []
        var displayError: String?
        do { allDisplays = try displays() } catch { displayError = error.localizedDescription }
        let maps = currentNameMaps()
        let speakers = SpeakerResolver.buildSpeakers(outputs: listOutputs(), displays: allDisplays,
                                                     customNames: maps.custom,
                                                     cachedNames: maps.cached)
        state.speakers = speakers
        state.active = speakers.first(where: { $0.output.isDefault })
        if state.active?.output.uid != previousUID { state.mutedRestorePercent = nil }
        state.error = displayError
        state.level = nil
        if let active = state.active {
            switch active.backend {
            case .coreAudio(let deviceID):
                state.level = readCoreAudioVolume(deviceID)
            case .ddc(let serial):
                do {
                    let volume = try readDDCVolume(serial)
                    if let level = VolumeLevel.fromDDC(volume) {
                        state.level = level
                    } else {
                        state.error = "Display reports no usable volume range"
                    }
                } catch {
                    state.error = error.localizedDescription
                }
            case .unavailable:
                break
            }
        }
        state.busy = pendingDDC != nil
        emit()
    }

    private func scheduleDDCWriteIfNeeded() {
        guard !ddcWriteScheduled else { return }
        ddcWriteScheduled = true
        queue.async {
            self.ddcWriteScheduled = false
            self.executePendingDDCWrite()
        }
    }

    private func executePendingDDCWrite() {
        guard let pending = pendingDDC else { return }
        pendingDDC = nil
        // Slow work first: use the max captured with the gesture, else read it.
        var maxValue = pending.maxValue.flatMap { $0 > 0 ? $0 : nil }
        if maxValue == nil {
            guard let volume = try? readDDCVolume(pending.serial),
                  let level = VolumeLevel.fromDDC(volume) else {
                state.error = "Display reports no usable volume range"
                state.busy = false
                emit()
                return
            }
            state.level = level
            maxValue = volume.max
        }
        guard let maxValue, maxValue > 0 else {
            state.error = "Display reports no usable volume range"
            state.busy = false
            emit()
            return
        }
        // Final revalidation immediately before the write.
        let allDisplays = (try? displays()) ?? []
        guard let live = liveDefault(), live.uid == pending.uid,
              case .ddc(let serial) = SpeakerResolver.resolveBackend(for: live, displays: allDisplays),
              serial == pending.serial else {
            refreshOnQueue()
            return
        }
        let raw = UInt16((Double(pending.percent) / 100 * Double(maxValue)).rounded())
        do {
            let written = try setDDCVolume(serial, raw)
            state.level = VolumeLevel.fromDDC(written)
            state.error = nil
        } catch {
            state.error = error.localizedDescription
        }
        state.busy = false
        emit()
    }
}
