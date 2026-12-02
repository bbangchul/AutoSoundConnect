import CoreAudio
import ServiceManagement
import SwiftUI

// Shortcuts CLI name lookup can distinguish decomposed and composed Hangul.
// Swift string comparison treats canonical equivalents as equal. Run by UUID.
private func macMediaShortcutID() throws -> String {
    let listing = Process()
    listing.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
    listing.arguments = ["list", "--show-identifiers"]
    let pipe = Pipe()
    listing.standardOutput = pipe
    try listing.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    listing.waitUntilExit()
    guard listing.terminationStatus == 0 else { throw ProbeError("Mac 단축어 목록을 읽지 못했습니다.") }
    let matches = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line -> UUID? in
        guard line.last == ")", let bracket = line.lastIndex(of: "("),
              line[..<bracket].trimmingCharacters(in: .whitespaces) == "XM5 Mac 재생 제어" else { return nil }
        return UUID(uuidString: String(line[line.index(after: bracket)..<line.index(before: line.endIndex)]))
    }
    guard matches.count == 1 else { throw ProbeError("‘XM5 Mac 재생 제어’ 단축어가 하나 설치되어 있어야 합니다.") }
    return matches[0].uuidString
}

enum LoginItem {
    static func setEnabled(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() }
        else { try SMAppService.mainApp.unregister() }
    }

    static func run(_ arguments: [String]) throws {
        switch arguments {
        case ["status"]: break
        case ["enable"]: try setEnabled(true)
        case ["disable"]: try setEnabled(false)
        default: throw ProbeError("Usage: --login-item status|enable|disable")
        }
        switch SMAppService.mainApp.status {
        case .enabled: print("enabled")
        case .notRegistered: print("notRegistered")
        case .requiresApproval: print("requiresApproval")
        case .notFound: print("notFound")
        @unknown default: print("unknown")
        }
    }
}

private final class MenuModel: ObservableObject {
    @Published var output = "확인 중"
    @Published var mode = ControlMode.auto
    @Published var reason = "자동 전환 대기 중"
    @Published var hold = ""
    @Published var canSelectMac = false
    @Published var canYield = false
    @Published var login = SMAppService.mainApp.status
    @Published var loginError = ""
    @Published var handoffMessage = ""
    @Published var busy = false
    @Published var receiving = false
    @Published var pairingReady = false
    private var receiver: HandoffReceiver?
    private var controller: OutputController?
    private var observer: RouteObservation?

    init() {
        mode = ControlMode(rawValue: UserDefaults.standard.string(forKey: "controlMode") ?? "") ?? .auto
        observer = RouteObservation(automatic: { [weak self] in self?.mode == .auto },
                                    invalidateCandidate: { [weak self] in self?.controller?.policy.clearCandidate() },
                                    refresh: { [weak self] topology in self?.refresh(topology: topology) })
        observer?.update()
        if UserDefaults.standard.bool(forKey: "receiveHandoffs") { setReceiving(true) }
    }

    private func refreshDevices() {
        let devices = outputDevices() ?? []
        let headset = devices.first { stringProperty($0, kAudioObjectPropertyName) == "WH-1000XM5" }
        let speaker = devices.first { readNumber($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn }
        if controller == nil, let headsetUID = headset.flatMap(uid), let speakerUID = speaker.flatMap(uid) {
            controller = OutputController(headset: headsetUID, fallback: speakerUID, mode: mode)
        }
        canSelectMac = controller.map { devices.compactMap(uid).contains($0.headset) } ?? false
        canYield = controller.map { devices.compactMap(uid).contains($0.fallback) } ?? false
    }

    private func refresh(topology: Bool) -> TimeInterval? {
        if topology { refreshDevices() }
        let delay = controller?.poll()
        if let controller {
            if mode != controller.policy.mode {
                mode = controller.policy.mode
                UserDefaults.standard.set(mode.rawValue, forKey: "controlMode")
            }
            reason = controller.recentAction
            switch (mode, controller.lastReason) {
            case (.auto, "auto_hold=call_or_microphone"): hold = "통화 또는 마이크 사용 감지"
            case (.auto, "auto_hold=unknown_signals"): hold = "활동 신호 확인 대기"
            case (.auto, "auto_hold=unmanaged_or_missing_default"): hold = "현재 출력은 자동 전환 대상에서 제외됨"
            default: hold = ""
            }
        } else {
            hold = "XM5와 내장 출력을 확인하는 중"
        }
        output = readNumber(system, defaultProperty).flatMap { stringProperty($0, kAudioObjectPropertyName) } ?? "확인할 수 없음"
        return delay
    }

    func choose(_ selection: ControlMode) {
        mode = selection
        UserDefaults.standard.set(selection.rawValue, forKey: "controlMode")
        controller?.choose(selection)
        if controller == nil { reason = selection == .pause ? "사용자가 자동 전환을 중지함" : "사용자가 자동 전환을 시작함" }
        observer?.update()
    }

    func setLogin(_ enabled: Bool) {
        do {
            try LoginItem.setEnabled(enabled)
            loginError = ""
        } catch { loginError = error.localizedDescription }
        login = SMAppService.mainApp.status
    }

    func setReceiving(_ enabled: Bool) {
        receiver = nil
        receiving = false
        pairingReady = false
        UserDefaults.standard.set(enabled, forKey: "receiveHandoffs")
        guard enabled else { return }
        do {
            receiver = try HandoffReceiver(handle: { [weak self] mode, completion in
                self?.handoff(mode, completion: completion)
            }, status: { [weak self] ready, error in
                self?.pairingReady = ready
                if !error.isEmpty { self?.handoffMessage = "단축어 연결 오류 · \(error)" }
            })
            receiving = true
        } catch { handoffMessage = error.localizedDescription }
    }

    func copyPairingURL() {
        guard let url = receiver?.pairingURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
    }

    func handoff(_ target: ControlMode, completion: @escaping (Bool, String) -> Void = { _, _ in }) {
        guard !busy else { completion(false, "전환 중입니다."); return }
        guard let controller, target == .mac ? canSelectMac : canYield else {
            handoffMessage = "대상 출력이 연결되어 있지 않습니다."
            completion(false, handoffMessage)
            return
        }
        busy = true
        func finish(_ success: Bool, _ message: String) {
            handoffMessage = message
            busy = false
            completion(success, message)
        }
        let isMac = target == .mac
        if isMac {
            choose(.mac)
            guard defaultUID() == controller.headset else { finish(false, controller.recentAction); return }
        } else {
            // Pause the player before opening the Mac speakers.
            choose(.pause)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        guard let input = Bundle.main.url(forResource: isMac ? "play" : "pause", withExtension: "txt") else {
            finish(false, "재생 제어 파일을 찾을 수 없습니다."); return
        }
        func yieldWhenQuiet(until deadline: TimeInterval) {
            if let device = readNumber(system, defaultProperty), processActivity(on: device).output == false {
                self.choose(.iphone)
                guard defaultUID() == controller.fallback else { finish(false, controller.recentAction); return }
                finish(true, "Mac 일시정지 요청 전달 · iPhone에 양보")
            } else if ProcessInfo.processInfo.systemUptime < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { yieldWhenQuiet(until: deadline) }
            } else {
                finish(false, "Mac 출력 활동이 남아 있어 출력 전환을 보류했습니다.")
            }
        }
        process.terminationHandler = { task in
            DispatchQueue.main.async {
                guard task.terminationStatus == 0 else {
                    finish(false, "Mac 재생 제어 실패 · ‘XM5 Mac 재생 제어’ 단축어와 플레이어를 확인하세요.")
                    return
                }
                if isMac { finish(true, "XM5 선택 · Mac 재생 요청 전달") }
                else { yieldWhenQuiet(until: ProcessInfo.processInfo.systemUptime + 4) }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let id = try macMediaShortcutID()
                process.arguments = ["run", id, "--input-path", input.path]
                try process.run()
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
                    if process.isRunning { process.terminate() }
                }
            } catch {
                DispatchQueue.main.async { finish(false, String(describing: error)) }
            }
        }
    }
}

struct AutoSoundMenuApp: App {
    @StateObject private var model: MenuModel

    init() {
        let model = MenuModel()
        _model = StateObject(wrappedValue: model)
    }

    var body: some Scene {
        MenuBarExtra("AutoSoundConnect", systemImage: "headphones") {
            Text("Mac 출력 · \(model.output)")
                .onAppear { model.login = SMAppService.mainApp.status }
            Text("최근 동작 · \(model.reason)")
            if !model.hold.isEmpty { Text(model.hold) }
            Divider()
            Menu("이 기기에서 듣기") {
                Button("Mac 재생") { model.handoff(.mac) }.disabled(model.busy || !model.canSelectMac)
                Text("iPhone 재생 중에는 iPhone 단축어에서 Mac을 선택하세요.")
                Toggle("iPhone 단축어 연결", isOn: Binding(get: { model.receiving }, set: model.setReceiving))
                Button("단축어 연결 주소 복사") { model.copyPairingURL() }.disabled(!model.pairingReady)
                if !model.handoffMessage.isEmpty { Text(model.handoffMessage) }
            }
            ForEach([ControlMode.auto, .mac, .iphone, .pause], id: \.self) { mode in
                Button {
                    model.choose(mode)
                } label: {
                    let titles: [ControlMode: String] = [.auto: "자동 전환", .mac: "Mac으로 전환", .iphone: "iPhone에 양보", .pause: "자동 전환 중지"]
                    if model.mode == mode { Label(titles[mode]!, systemImage: "checkmark") }
                    else { Text(titles[mode]!) }
                }
                .disabled(model.busy || (mode == .mac && !model.canSelectMac) || (mode == .iphone && !model.canYield))
            }
            Divider()
            Toggle("로그인 시 실행", isOn: Binding(
                get: { model.login == .enabled || model.login == .requiresApproval },
                set: model.setLogin
            ))
            if model.login == .requiresApproval {
                Button("시스템 설정에서 로그인 항목 승인…") { SMAppService.openSystemSettingsLoginItems() }
            }
            if model.login == .notFound { Text("macOS에서 로그인 항목을 찾을 수 없음") }
            if !model.loginError.isEmpty { Text("로그인 항목 변경 실패 · \(model.loginError)") }
            Divider()
            Button("종료") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}
