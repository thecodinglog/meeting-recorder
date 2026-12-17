import AppKit
import CoreAudio
import SwiftUI

struct RecordingAlertState {
    enum Kind: Hashable {
        case microphone, system, disk, inputChanged, outputChanged
    }

    private(set) var active = Set<Kind>()
    private var announced = Set<Kind>()
    private var diskStage = 0
    private var micLastSound: TimeInterval
    private var systemLastSound: TimeInterval

    init(now: TimeInterval) {
        micLastSound = now
        systemLastSound = now
    }

    mutating func resetMicrophone(now: TimeInterval) {
        micLastSound = now
        active.remove(.microphone)
    }

    mutating func resetSystem(now: TimeInterval) {
        systemLastSound = now
        active.remove(.system)
    }

    mutating func observe(now: TimeInterval, system: Float, microphone: Float, micEnabled: Bool,
                          systemEnabled: Bool = true) -> [Kind] {
        if microphone > 0 || !micEnabled { resetMicrophone(now: now) }
        if system > 0 || !systemEnabled { resetSystem(now: now) }
        var events: [Kind] = []
        if micEnabled, now - micLastSound >= 30, mark(.microphone) { events.append(.microphone) }
        if now - systemLastSound >= 60, mark(.system) { events.append(.system) }
        return events
    }

    mutating func updateDisk(minutes: Int?) -> Bool {
        if let minutes, minutes >= 30 {
            active.remove(.disk)
            diskStage = 0
            return false
        }
        active.insert(.disk)
        let stage: Int
        switch minutes ?? 29 {
        case 0...1: stage = 4
        case 2...4: stage = 3
        case 5...9: stage = 2
        default: stage = 1
        }
        guard stage > diskStage else { return false }
        diskStage = stage
        return true
    }

    mutating func mark(_ kind: Kind) -> Bool {
        active.insert(kind)
        return announced.insert(kind).inserted
    }

    /// PCM 원본, 트랙과 합본, 버퍼 헤더를 합산하고 저장 마무리용으로 256 MiB를 남긴다.
    static func remainingMinutes(bytes: Int64, withMicrophone: Bool) -> Int {
        let perSecond: Int64 = withMicrophone ? 340_000 : 230_000
        let available = max(0, bytes) - 256 * 1_024 * 1_024
        return Int(max(0, available) / (perSecond * 60))
    }
}

/// 녹음 중 기존 음량계가 집계한 초당 최댓값을 사용한다. 오디오는 별도로 수집하지 않는다.
@MainActor
final class RecordingAlertMonitor: ObservableObject {
    @Published var silenceEnabled = UserDefaults.standard.object(forKey: "alerts.silence") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(silenceEnabled, forKey: "alerts.silence")
            resetSilence()
        }
    }
    @Published var diskEnabled = UserDefaults.standard.object(forKey: "alerts.disk") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(diskEnabled, forKey: "alerts.disk")
            nextDiskCheck = 0
            if diskEnabled { checkSpace() }
            else {
                diskTask?.cancel()
                diskTask = nil
                remainingMinutes = nil
                diskWarning = false
            }
        }
    }
    @Published var deviceEnabled = UserDefaults.standard.object(forKey: "alerts.device") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(deviceEnabled, forKey: "alerts.device")
            observeDevices()
        }
    }
    @Published private(set) var silenceMessage: String?
    @Published private(set) var remainingMinutes: Int?
    @Published private(set) var diskWarning = false
    private var state = RecordingAlertState(now: 0)
    private var folder: URL?
    private var withMicrophone = false
    private var nextDiskCheck: TimeInterval = 0
    private var diskTask: Task<Void, Never>?
    private var devices: RecordingAlertDevices?
    private let panel = RecordingAlertPanel()

    var capacityText: String? {
        guard let minutes = remainingMinutes else { return diskWarning ? "저장 공간을 확인할 수 없습니다." : nil }
        if minutes == 0 { return "저장 공간 부족 · 남은 시간 1분 미만" }
        let time = minutes >= 60 ? "\(minutes / 60)시간 \(minutes % 60)분" : "\(minutes)분"
        return diskWarning ? "저장 공간 부족 · 약 \(time) 남음" : "예상 녹음 가능 시간 약 \(time)"
    }

    func begin(folder: URL, withMicrophone: Bool) {
        end()
        panel.hide()
        self.folder = folder
        self.withMicrophone = withMicrophone
        state = RecordingAlertState(now: ProcessInfo.processInfo.systemUptime)
        observeDevices()
        checkSpace()
    }

    func end() {
        folder = nil
        devices = nil
        diskTask?.cancel()
        diskTask = nil
        nextDiskCheck = 0
        remainingMinutes = nil
        diskWarning = false
        silenceMessage = nil
    }

    func interrupted() {
        guard folder != nil else { return }
        panel.show("녹음이 중단되었습니다. 메뉴바에서 저장 상태와 오류를 확인하세요.")
    }

    func resetMicrophone() {
        state.resetMicrophone(now: ProcessInfo.processInfo.systemUptime)
        updateSilenceMessage()
    }

    func resetSystem() {
        state.resetSystem(now: ProcessInfo.processInfo.systemUptime)
        updateSilenceMessage()
    }

    func resetSilence() {
        _ = state.observe(now: ProcessInfo.processInfo.systemUptime, system: 1, microphone: 1, micEnabled: false)
        silenceMessage = nil
    }

    func observe(system: Float, microphone: Float, micEnabled: Bool, systemEnabled: Bool) {
        guard folder != nil else { return }
        if silenceEnabled {
            let new = state.observe(now: ProcessInfo.processInfo.systemUptime, system: system,
                                    microphone: microphone, micEnabled: micEnabled, systemEnabled: systemEnabled)
            updateSilenceMessage()
            if !new.isEmpty, let silenceMessage { panel.show(silenceMessage) }
        }
        checkSpace()
    }

    private func updateSilenceMessage() {
        let message: String?
        switch (state.active.contains(.microphone), state.active.contains(.system)) {
        case (true, true): message = "마이크와 시스템 소리가 들리지 않습니다. 입력과 출력을 확인하세요."
        case (true, false): message = "마이크가 30초 이상 조용합니다. 입력 장치와 음소거를 확인하세요."
        case (false, true): message = "시스템 소리가 1분 이상 조용합니다. 출력 장치를 확인하세요."
        case (false, false): message = nil
        }
        if message != silenceMessage { silenceMessage = message }
    }

    private func checkSpace() {
        let now = ProcessInfo.processInfo.systemUptime
        guard diskEnabled, let folder, diskTask == nil, now >= nextDiskCheck else { return }
        nextDiskCheck = now + ((remainingMinutes ?? 30) < 5 ? 10 : 60)
        diskTask = Task { [weak self] in
            let available = await Task.detached(priority: .utility) {
                RecordingDestination.capacity(folder)
            }.value
            guard let self, !Task.isCancelled, self.folder == folder, self.diskEnabled else { return }
            self.diskTask = nil
            let minutes = available.map { RecordingAlertState.remainingMinutes(bytes: $0, withMicrophone: self.withMicrophone) }
            if let minutes, minutes < 5 { self.nextDiskCheck = now + 10 }
            if minutes != self.remainingMinutes { self.remainingMinutes = minutes }
            let new = self.state.updateDisk(minutes: minutes)
            let low = self.state.active.contains(.disk)
            if self.diskWarning != low { self.diskWarning = low }
            if new, let text = self.capacityText {
                let urgent = (minutes ?? 30) <= 1
                self.panel.show(urgent ? "\(text). 녹음을 마치고 여유 공간을 확보하세요." : text)
            }
        }
    }

    private func observeDevices() {
        devices = nil
        guard deviceEnabled, let folder else { return }
        devices = RecordingAlertDevices(withMicrophone: withMicrophone) { [weak self] input in
            guard let self, self.deviceEnabled, self.folder == folder,
                  self.state.mark(input ? .inputChanged : .outputChanged) else { return }
            self.panel.show(input ? "입력 장치가 바뀌거나 연결이 끊겼습니다. 마이크 음량을 확인하세요."
                                  : "출력 장치가 바뀌거나 연결이 끊겼습니다. 시스템 음량을 확인하세요.")
        }
    }
}

/// 기본 오디오 경로의 변경만 구독한다. 녹음 종료 시 등록을 해제한다.
private final class RecordingAlertDevices {
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init(withMicrophone: Bool, changed: @escaping @MainActor (Bool) -> Void) {
        for input in (withMicrophone ? [true, false] : [false]) {
            var address = AudioObjectPropertyAddress(
                mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let listener: AudioObjectPropertyListenerBlock = { _, _ in
                Task { @MainActor in changed(input) }
            }
            if AudioObjectAddPropertyListenerBlock(system, &address, .main, listener) == noErr {
                listeners.append((address, listener))
            }
        }
    }

    deinit {
        for (original, listener) in listeners {
            var address = original
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, listener)
        }
    }
}

struct RecordingCapacityPreview: View {
    let root: URL
    let microphone: Bool
    @State private var minutes: Int?
    var body: some View {
        Group {
            if let minutes {
                let time = minutes == 0 ? "1분 미만" : minutes >= 60 ? "\(minutes / 60)시간 \(minutes % 60)분" : "\(minutes)분"
                Label("예상 녹음 가능 시간 \(time)", systemImage: "internaldrive")
                    .font(.caption).foregroundStyle(minutes < 30 ? Color.orange : Color.secondary)
            } else { Color.clear.frame(height: 0) }
        }.task(id: "\(root.path)/\(microphone)") {
            let value = await RecordingDestination.estimate(root: root, microphone: microphone,
                                                            allowCreation: root == RecordingStorage.defaultFolder)
            if !Task.isCancelled { minutes = value }
        }
    }
}

struct RecordingAlertBanner: View {
    @ObservedObject private var alerts: RecordingAlertMonitor
    init(recorder: Recorder) { alerts = recorder.alerts }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let text = alerts.silenceMessage {
                Label(text, systemImage: "speaker.slash").foregroundStyle(.orange)
            }
            if let text = alerts.capacityText {
                Label(text, systemImage: "externaldrive")
                    .foregroundStyle(alerts.diskWarning ? Color.orange : Color.secondary)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
private final class RecordingAlertPanel {
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?

    func show(_ text: String) {
        hide()
        guard let screen = NSScreen.main?.visibleFrame else { return }
        let view = NSHostingView(rootView: Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.callout.weight(.medium)).padding(14).frame(width: 320, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)))
        let size = view.fittingSize
        let panel = NSPanel(contentRect: NSRect(x: screen.maxX - size.width - 16, y: screen.maxY - size.height - 16,
                                                width: size.width, height: size.height),
                            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.contentView = view
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        self.panel = panel
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.hide()
        }
    }

    func hide() {
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel = nil
    }
}
