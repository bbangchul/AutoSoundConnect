import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import IOBluetooth

let system = AudioObjectID(kAudioObjectSystemObject)

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
}

func readNumber(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
    var property = address(selector)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout.size(ofValue: value))
    let status = AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value)
    return status == noErr ? value : nil
}

func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
    var property = address(selector)
    property.mScope = scope
    var size: UInt32 = 0
    let sizeStatus = AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size)
    guard sizeStatus == noErr else { return nil }
    guard size > 0 else { return [] }

    var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
    let readStatus = devices.withUnsafeMutableBufferPointer { buffer in
        AudioObjectGetPropertyData(object, &property, 0, nil, &size, buffer.baseAddress!)
    }
    guard readStatus == noErr else { return nil }
    return Array(devices.prefix(Int(size) / MemoryLayout<AudioObjectID>.stride))
}

func outputDevices() -> [AudioObjectID]? {
    objectList(system, kAudioHardwarePropertyDevices)?.filter { device in
        var streams = address(kAudioDevicePropertyStreams)
        streams.mScope = kAudioDevicePropertyScopeOutput
        var streamSize: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamSize) == noErr && streamSize > 0
    }
}

func stringProperty(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var property = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout.size(ofValue: value))
    let status = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value)
    guard status == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

let defaultProperty = kAudioHardwarePropertyDefaultOutputDevice

func uid(_ device: AudioObjectID) -> String? {
    stringProperty(device, kAudioDevicePropertyDeviceUID)
}

func defaultUID() -> String? {
    readNumber(system, defaultProperty).flatMap(uid)
}

func log(_ message: String) {
    print("\(ISO8601DateFormatter().string(from: Date())) \(message)")
    fflush(stdout)
}

struct ProbeError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func writable() throws -> Bool {
    var property = address(defaultProperty)
    var result = DarwinBoolean(false)
    let status = AudioObjectIsPropertySettable(system, &property, &result)
    guard status == noErr else { throw ProbeError("Settable check failed (OSStatus \(status))") }
    return result.boolValue
}

func list() throws {
    guard let devices = outputDevices() else { throw ProbeError("Cannot enumerate output devices") }
    let current = defaultUID()
    if devices.isEmpty { log("No output devices visible to Core Audio.") }
    for device in devices {
        let id = uid(device)
        let name = stringProperty(device, kAudioObjectPropertyName) ?? "Unnamed device"
        let running = readNumber(device, kAudioDevicePropertyDeviceIsRunningSomewhere)
        let activity = running.map { $0 == 0 ? "idle" : "running" } ?? "unknown"
        log("\(device) \(name) uid=\(id ?? "unknown")\(id != nil && id == current ? " [default]" : "") device_io=\(activity)")
    }
    log("default_output_settable=\(try writable())")
    guard let processes = objectList(system, kAudioHardwarePropertyProcessObjectList) else {
        log("process_output_io=unavailable")
        return
    }
    var active = 0
    var unknown = 0
    for process in processes {
        guard let running = readNumber(process, kAudioProcessPropertyIsRunningOutput) else {
            unknown += 1
            continue
        }
        guard running != 0 else { continue }
        active += 1
        let outputs = objectList(process, kAudioProcessPropertyDevices, scope: kAudioDevicePropertyScopeOutput)
        let ids = outputs?.map { uid($0) ?? "unknown" }.joined(separator: ",") ?? "unknown"
        let pid = readNumber(process, kAudioProcessPropertyPID).map(String.init) ?? "unknown"
        log("pid=\(pid) output_io=running output_uids=[\(ids)]")
    }
    log("process_output_io_active=\(active) unknown=\(unknown)")
}

// Subscribe before the write. Require both the callback and a fresh HAL readback.
func select(_ target: String) throws {
    guard var device = outputDevices()?.first(where: { uid($0) == target }) else {
        throw ProbeError("Output UID unavailable: \(target)")
    }
    guard try writable() else { throw ProbeError("Default output is read-only") }
    if defaultUID() == target { log("default_output_unchanged=\(target)"); return }

    let changed = DispatchSemaphore(value: 0)
    let queue = DispatchQueue(label: "AudioProbe.defaultOutput")
    let listener: AudioObjectPropertyListenerBlock = { _, _ in
        let current = defaultUID()
        log("default_output_notification=\(current ?? "unknown")")
        if current == target { changed.signal() }
    }
    var property = address(defaultProperty)
    let added = AudioObjectAddPropertyListenerBlock(system, &property, queue, listener)
    guard added == noErr else { throw ProbeError("Listener registration failed (OSStatus \(added))") }
    defer { AudioObjectRemovePropertyListenerBlock(system, &property, queue, listener) }

    let status = AudioObjectSetPropertyData(system, &property, 0, nil,
                                            UInt32(MemoryLayout.size(ofValue: device)), &device)
    guard status == noErr else { throw ProbeError("Default output write failed (OSStatus \(status))") }
    guard changed.wait(timeout: .now() + 3) == .success, defaultUID() == target else {
        throw ProbeError("Default output change unconfirmed; current=\(defaultUID() ?? "unknown")")
    }
    log("default_output_verified=\(target)")
}

func changeOutput(_ target: String, testRecovery: Bool) throws {
    guard let original = defaultUID() else { throw ProbeError("Cannot identify original default output") }
    if testRecovery && original == target { throw ProbeError("Choose a different output for recovery test") }
    log("original_default_output=\(original)")
    do {
        try select(target)
        if testRecovery { throw InjectedFailure() }
    } catch {
        log("selection_error=\(error)")
        let current = defaultUID()
        if current == target && current != original {
            try select(original)
            log("restored_default_output=\(original)")
            if testRecovery && error is InjectedFailure { return }
        } else {
            log("observed_default_output=\(current ?? "unknown")")
        }
        throw error
    }
}

struct InjectedFailure: Error, CustomStringConvertible {
    let description = "Injected failure after verified change"
}

// For classic Bluetooth outputs whose HAL UID is "<Bluetooth address>:output".
// Match the paired device by its address even while its HAL output is absent.
func probeBluetooth(_ action: String, outputUID: String) throws {
    let suffix = ":output"
    guard outputUID.hasSuffix(suffix) else { throw ProbeError("Expected a Bluetooth :output UID") }
    func canonical(_ address: String) -> String {
        address.replacingOccurrences(of: "-", with: ":").uppercased()
    }
    let address = canonical(String(outputUID.dropLast(suffix.count)))
    guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice],
          let device = paired.first(where: { canonical($0.addressString ?? "") == address }) else {
        throw ProbeError("Paired Bluetooth device unavailable for UID \(outputUID)")
    }

    func outputPresent() -> Bool? {
        guard let devices = outputDevices() else { return nil }
        let uids = devices.compactMap(uid)
        if uids.contains(outputUID) { return true }
        return uids.count == devices.count ? false : nil
    }
    let initialLink = device.isConnected()
    let initialOutput = outputPresent()
    log("bt_action=\(action) uid=\(outputUID) link_before=\(initialLink) output_before=\(initialOutput.map(String.init) ?? "unknown")")
    if action == "status" { return }

    let opening = action == "open"
    let start = ProcessInfo.processInfo.systemUptime
    func elapsedMS() -> Int { Int((ProcessInfo.processInfo.systemUptime - start) * 1000) }
    // Both SDK calls are synchronous. Observation times are upper bounds.
    let status = opening ? device.openConnection() : device.closeConnection()
    log("bt_request=\(action) io_return=\(status) request_ms=\(elapsedMS())")
    let deadline = ProcessInfo.processInfo.systemUptime + 15
    var linkObserved = false
    var outputObserved = false
    repeat {
        let link = device.isConnected()
        let output = outputPresent()
        if !linkObserved && link == opening {
            log("mac_link=\(link) first_seen_ms=\(elapsedMS()) baseline_matched=\(initialLink == opening)")
            linkObserved = true
        }
        if !outputObserved && output == opening {
            log("hal_output_present=\(opening) first_seen_ms=\(elapsedMS()) baseline=\(initialOutput.map(String.init) ?? "unknown")")
            outputObserved = true
        }
        if status != kIOReturnSuccess || (link == opening && output == opening) ||
            ProcessInfo.processInfo.systemUptime >= deadline {
            log("link_after=\(link) output_after=\(output.map(String.init) ?? "unknown") default_after=\(defaultUID() ?? "unknown")")
            guard status == kIOReturnSuccess else { throw ProbeError("Bluetooth request returned \(status)") }
            guard link == opening && output == opening else { throw ProbeError("Observation timed out") }
            return
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    } while true
}

func inputIdleSeconds() -> Double? {
    // kCGAnyInputEventType is the all-ones CGEventType in CGEventTypes.h.
    let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState,
                                                       eventType: CGEventType(rawValue: UInt32.max)!)
    return idle.isFinite && idle >= 0 ? idle : nil
}

func observeActivity(seconds: Int) {
    let center = NSWorkspace.shared.notificationCenter
    let events: [(Notification.Name, String)] = [
        (NSWorkspace.screensDidSleepNotification, "screen_sleep"),
        (NSWorkspace.screensDidWakeNotification, "screen_wake"),
        (NSWorkspace.willSleepNotification, "system_will_sleep"),
        (NSWorkspace.didWakeNotification, "system_did_wake"),
        (NSWorkspace.sessionDidResignActiveNotification, "session_inactive"),
        (NSWorkspace.sessionDidBecomeActiveNotification, "session_active")
    ]
    func sample(_ event: String) {
        let value = inputIdleSeconds().map { String(format: "%.3f", $0) } ?? "unknown"
        log("activity_event=\(event) input_idle_s=\(value) lock_state=unknown")
    }
    let observers = events.map { name, label in
        center.addObserver(forName: name, object: nil, queue: .main) { _ in sample(label) }
    }
    defer { for observer in observers { center.removeObserver(observer) } }
    let heartbeat = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in sample("sample") }
    defer { heartbeat.invalidate() }
    sample("start")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: TimeInterval(seconds)))
    sample("end")
}

enum ControlMode: String { case auto, mac, iphone, pause }
enum Route: Equatable { case mac, iphone }

struct RoutePolicy {
    var mode = ControlMode.auto
    private var candidate: Route?
    private var since = 0.0
    private(set) var cooldownUntil = 0.0
    var confirmationAt: Double? { candidate == nil ? nil : since + 3 }

    mutating func clearCandidate() {
        candidate = nil
    }

    mutating func routeAttemptFinished(at now: Double) {
        clearCandidate()
        cooldownUntil = now + 10
    }

    mutating func evaluate(now: Double, current: Route, idle: Double?,
                           outputActive: Bool?, callOrMic: Bool?) -> Route? {
        guard mode == .auto, now >= cooldownUntil, callOrMic == false,
              let idle, let outputActive else { clearCandidate(); return nil }
        let wanted: Route
        if current == .iphone && idle <= 15 && outputActive {
            wanted = .mac
        } else if current == .mac && idle >= 30 && !outputActive {
            wanted = .iphone
        } else {
            clearCandidate()
            return nil
        }
        if wanted != candidate || now > since + 5 {
            candidate = wanted
            since = now
        }
        return now - since >= 3 ? wanted : nil
    }
}

func processActivity(on device: AudioObjectID) -> (output: Bool?, callOrMic: Bool?) {
    guard let processes = objectList(system, kAudioHardwarePropertyProcessObjectList) else {
        return (nil, nil)
    }
    var active = false
    let callApps = ["us.zoom.xos", "com.microsoft.teams", "com.microsoft.teams2", "com.apple.facetime",
                    "com.apple.telephonyutilities.callservicesd"]
    for process in processes {
        guard let input = readNumber(process, kAudioProcessPropertyIsRunningInput) else { return (nil, nil) }
        if input != 0 { return (nil, true) }
        guard let output = readNumber(process, kAudioProcessPropertyIsRunningOutput) else { return (nil, nil) }
        if output == 0 { continue }
        if let bundle = stringProperty(process, kAudioProcessPropertyBundleID),
           callApps.contains(bundle.lowercased()) { return (nil, true) }
        guard let devices = objectList(process, kAudioProcessPropertyDevices, scope: kAudioDevicePropertyScopeOutput)
        else { return (nil, nil) }
        active = active || devices.contains(device)
    }
    return (active, false)
}

final class OutputController {
    let headset: String
    let fallback: String
    var policy = RoutePolicy()
    var previous = defaultUID()
    var lastReason = ""
    private(set) var recentAction = "자동 전환 대기 중"
    init(headset: String, fallback: String, mode: ControlMode = .auto) {
        self.headset = headset
        self.fallback = fallback
        policy.mode = mode
        if mode != .auto { recentAction = "저장된 수동 설정 유지" }
    }
    func report(_ reason: String) {
        if reason != lastReason { log(reason); lastReason = reason }
    }
    func apply(_ route: Route) {
        let target = route == .mac ? headset : fallback
        do {
            try changeOutput(target, testRecovery: false)
            if policy.mode == .auto {
                recentAction = route == .mac ? "Mac 입력과 출력 활동이 지속되어 XM5 선택" : "Mac 입력과 출력 활동이 없어 iPhone에 양보"
            } else {
                recentAction = route == .mac ? "수동 선택으로 XM5 사용" : "수동 선택으로 iPhone에 양보"
            }
        } catch {
            recentAction = "출력 전환 실패 · \(error)"
            log("route_error=\(error)")
        }
        previous = defaultUID()
        policy.routeAttemptFinished(at: ProcessInfo.processInfo.systemUptime)
    }
    // Returns the next time-based check. Audio changes independently wake the observer.
    @discardableResult func poll() -> TimeInterval? {
        guard policy.mode == .auto else { return nil }
        let device = readNumber(system, defaultProperty)
        let current = device.flatMap(uid)
        if let previous, let current, current != previous {
            policy.mode = .pause
            policy.clearCandidate()
            recentAction = "Mac 기본 출력이 외부에서 변경되어 자동 전환 중지"
            report("mode=pause reason=external_route_change")
            return nil
        }
        guard let device, let current, current == headset || current == fallback else {
            policy.clearCandidate()
            report("auto_hold=unmanaged_or_missing_default")
            return nil
        }
        previous = current
        let signals = processActivity(on: device)
        let idle = inputIdleSeconds()
        if signals.callOrMic == true { report("auto_hold=call_or_microphone") }
        else if signals.callOrMic == nil || idle == nil { report("auto_hold=unknown_signals") }
        else { report("mode=auto monitoring") }
        let now = ProcessInfo.processInfo.systemUptime
        if let route = policy.evaluate(now: now,
                                       current: current == headset ? .mac : .iphone, idle: idle,
                                       outputActive: signals.output, callOrMic: signals.callOrMic) {
            apply(route)
            return 10
        }
        if let deadline = policy.confirmationAt { return max(0.05, deadline - now) }
        if policy.cooldownUntil > now { return policy.cooldownUntil - now }
        guard let idle, let active = signals.output, signals.callOrMic == false else {
            return signals.callOrMic == true ? nil : 30
        }
        if current == headset && !active { return max(0.1, 30 - idle) }
        // Input alone can become relevant while an existing speaker stream keeps running.
        if current == fallback && active { return 5 }
        return nil
    }
    func choose(_ mode: ControlMode) {
        policy.mode = mode
        policy.clearCandidate()
        previous = defaultUID()
        log("mode=\(mode.rawValue)")
        if mode == .pause { recentAction = "사용자가 자동 전환을 중지함" }
        if mode == .auto { recentAction = "사용자가 자동 전환을 시작함" }
        if mode == .mac { apply(.mac) }
        if mode == .iphone { apply(.iphone) }
    }
}

// HAL notifications are delivered on the main queue, serialized with route selection.
final class RouteObservation {
    private struct Key: Hashable {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        var scope = kAudioObjectPropertyScopeGlobal
    }
    private var listeners: [Key: AudioObjectPropertyListenerBlock] = [:]
    private var deadline: Timer?
    private var wake: NSObjectProtocol?
    private var queued = false
    private var rebuild = false
    private var incomplete = false
    private let automatic: () -> Bool
    private let refresh: (_ topologyChanged: Bool) -> TimeInterval?
    private let invalidateCandidate: () -> Void

    init(automatic: @escaping () -> Bool, invalidateCandidate: @escaping () -> Void,
         refresh: @escaping (Bool) -> TimeInterval?) {
        self.automatic = automatic
        self.invalidateCandidate = invalidateCandidate
        self.refresh = refresh
        wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                  object: nil, queue: .main) { [weak self] _ in
            self?.signal(topology: true)
        }
    }

    private func subscribe() {
        var keys: Set<Key> = [Key(object: system, selector: defaultProperty),
                              Key(object: system, selector: kAudioHardwarePropertyDevices)]
        incomplete = false
        if automatic() {
            keys.insert(Key(object: system, selector: kAudioHardwarePropertyProcessObjectList))
            let processes = objectList(system, kAudioHardwarePropertyProcessObjectList)
            incomplete = processes == nil
            for process in processes ?? [] {
                keys.insert(Key(object: process, selector: kAudioProcessPropertyIsRunningInput))
                keys.insert(Key(object: process, selector: kAudioProcessPropertyIsRunningOutput))
                keys.insert(Key(object: process, selector: kAudioProcessPropertyDevices, scope: kAudioDevicePropertyScopeOutput))
            }
        }
        for key in Set(listeners.keys).subtracting(keys) { remove(key) }
        for key in keys.subtracting(listeners.keys) {
            var prop = address(key.selector)
            prop.mScope = key.scope
            let handler: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.signal(topology: key.selector == kAudioHardwarePropertyDevices ||
                             key.selector == kAudioHardwarePropertyProcessObjectList)
            }
            if AudioObjectAddPropertyListenerBlock(key.object, &prop, .main, handler) == noErr {
                listeners[key] = handler
            } else { incomplete = true }
        }
    }

    private func remove(_ key: Key) {
        guard let handler = listeners.removeValue(forKey: key) else { return }
        var prop = address(key.selector)
        prop.mScope = key.scope
        AudioObjectRemovePropertyListenerBlock(key.object, &prop, .main, handler)
    }

    private func signal(topology: Bool) {
        invalidateCandidate()
        rebuild = rebuild || topology
        guard !queued else { return }
        queued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queued = false
            let topology = self.rebuild
            self.rebuild = false
            self.update(topology: topology)
        }
    }

    func update(topology: Bool = true) {
        deadline?.invalidate()
        if topology { subscribe() }
        let wasAuto = automatic()
        var delay = refresh(topology)
        if wasAuto != automatic() { subscribe() }
        if incomplete { delay = min(delay ?? 30, 30) }
        guard let delay else { deadline = nil; return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.update(topology: self.incomplete)
        }
        timer.tolerance = min(0.3, delay * 0.05)
        RunLoop.main.add(timer, forMode: .common)
        deadline = timer
    }

    deinit {
        deadline?.invalidate()
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        for key in Array(listeners.keys) { remove(key) }
    }
}

func control(headset: String, fallback: String) throws {
    guard headset != fallback else { throw ProbeError("Choose two different output UIDs") }
    let controller = OutputController(headset: headset, fallback: fallback)
    let observer = RouteObservation(automatic: { controller.policy.mode == .auto },
                                    invalidateCandidate: { controller.policy.clearCandidate() }) { _ in controller.poll() }
    func command(_ line: String) {
        let word = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if word == "quit" { CFRunLoopStop(CFRunLoopGetMain()); return }
        guard let mode = ControlMode(rawValue: word) else {
            log("commands: auto | mac | iphone | pause | quit"); return
        }
        controller.choose(mode)
        observer.update()
    }
    log("mode=auto commands: auto | mac | iphone | pause | quit")
    // Commands and routing decisions share the main run loop. EOF ends this session.
    DispatchQueue.global().async {
        while let line = readLine() {
            DispatchQueue.main.async { command(line) }
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == "quit" { return }
        }
        DispatchQueue.main.async { command("quit") }
    }
    observer.update()
    withExtendedLifetime(observer) { CFRunLoopRun() }
}

#if MENU_APP
if CommandLine.arguments.dropFirst().first == "--login-item" {
    do { try LoginItem.run(Array(CommandLine.arguments.dropFirst(2))) }
    catch { log("login_item_error=\(error)"); exit(1) }
} else {
    AutoSoundMenuApp.main()
}
#else
let args = Array(CommandLine.arguments.dropFirst())
do {
    if args.isEmpty || args == ["list"] {
        try list()
    } else if args.count == 2 && ["select", "test-recovery"].contains(args[0]) {
        try changeOutput(args[1], testRecovery: args[0] == "test-recovery")
    } else if args.count == 3 && args[0] == "bt" && ["status", "open", "close"].contains(args[1]) {
        try probeBluetooth(args[1], outputUID: args[2])
    } else if args.count == 3 && args[0] == "control" {
        try control(headset: args[1], fallback: args[2])
    } else if args.first == "activity" {
        guard args.count <= 2, let seconds = Int(args.dropFirst().first ?? "60"), seconds > 0 else {
            throw ProbeError("Usage: AudioProbe activity [positive seconds]")
        }
        observeActivity(seconds: seconds)
    } else if args.count == 2 && args[0] == "iphone" {
        log("iphone_observer_report=\(args[1])")
    } else if args.count == 2 && args[0] == "heard" {
        log("xm5_listener_report=\(args[1]) default_output_at_report=\(defaultUID() ?? "unknown")")
    } else {
        throw ProbeError("Usage: AudioProbe [list | select UID | test-recovery UID | bt status|open|close UID | control HEADSET_UID FALLBACK_UID | activity [seconds] | iphone 'observation' | heard 'observation']")
    }
} catch {
    log("error=\(error)")
    exit(1)
}
#endif
