import ServiceManagement
import SwiftUI

/// 로그인할 때 자동 실행(시스템 설정 > 일반 > 로그인 항목)
enum LoginItem {
    static var isOn: Bool {
        [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
    }

    static func set(_ on: Bool) throws {
        if on {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// 처음 실행할 때 한 번만 켠다. 이후에는 설정에서 바꾼 대로 둔다.
    static func registerOnFirstLaunch() {
        let key = "loginItemInitialized"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        try? set(true)
    }

    static var statusText: String? {
        switch SMAppService.mainApp.status {
        case .requiresApproval: "시스템 설정 > 일반 > 로그인 항목에서 '회의 녹음기'를 허용해야 합니다."
        default: nil
        }
    }
}

struct SettingsView: View {
    @ObservedObject var recorder: Recorder
    @AppStorage(MeetingWatcher.enabledKey) private var detect = true
    @AppStorage(TranscriptionEngine.key) private var asrEngine = TranscriptionEngine.whisper.rawValue
    @AppStorage(MeetingWatcher.autoStopKey) private var autoStop = true
    @AppStorage(MeetingWatcher.phoneAutoRecordKey) private var phoneAutoRecord = true
    @AppStorage(MeetingWindowCapture.autoDetectKey) private var autoDetectWindow = false
    @AppStorage(MeetingWindowCapture.smartKey) private var smartCapture = false
    @State private var loginOn = LoginItem.isOn
    @State private var loginText = LoginItem.statusText

    var body: some View {
        Form {
            Section("저장 위치") {
                Text(recorder.baseFolder.path).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("폴더 변경…") { Task { await recorder.chooseStorageFolder() } }
                    Button("기본 위치로") { Task { await recorder.changeStorage(to: RecordingStorage.defaultFolder) } }
                        .disabled(recorder.baseFolder == RecordingStorage.defaultFolder)
                    Button("폴더 열기") { recorder.openFolder() }
                }
                .disabled(!recorder.canChangeStorage)
                if let message = recorder.storageMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
                if !recorder.canChangeStorage { Text("녹음·저장·편집·음성 전사가 끝나면 변경할 수 있습니다.").font(.caption).foregroundStyle(.secondary) }
            }
            Section("녹음") {
                SettingsToggle("내 마이크 함께 녹음", systemImage: "mic.fill",
                               isOn: $recorder.includeMicrophone)
                    .disabled(recorder.isRecording || recorder.isSaving || recorder.isStarting)
                SettingsToggle("녹음 후 자동 전사", systemImage: "text.badge.checkmark",
                               detail: Transcriber.isAvailable ? nil : "선택한 전사 모델의 실행 도구와 모델 파일 설치가 필요합니다.",
                               isOn: $recorder.autoTranscribe)
                    .disabled(!Transcriber.isAvailable)
                TranscriptionModelPicker()
                if recorder.autoTranscribe {
                    Picker("자동 전사 트랙", selection: $recorder.autoTranscriptionTrack) {
                        ForEach(TranscriptionTrack.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                SettingsToggle("녹음 중 잠자기 방지", systemImage: "moon.zzz.fill",
                               isOn: $recorder.preventSleepWhileRecording)
                SettingsToggle("녹음 중 화면 켜 두기", systemImage: "display",
                               detail: "배터리를 더 씁니다.",
                               isOn: $recorder.keepDisplayOnWhileRecording)
                    .disabled(!recorder.preventSleepWhileRecording)
            }

            Section("회의 화면 캡처") {
                SettingsToggle("회의 창 자동 인식", systemImage: "macwindow.badge.plus",
                               detail: "화면 녹화 권한이 필요합니다.",
                               isOn: $autoDetectWindow)
                    .onChange(of: autoDetectWindow) { _, on in
                        if on, !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
                    }
                if autoDetectWindow, !CGPreflightScreenCaptureAccess() {
                    HStack {
                        Text("화면 녹화 권한을 허용한 뒤 앱을 다시 실행하세요. 그전에는 캡처할 창을 직접 고릅니다.")
                            .font(.caption).foregroundStyle(.orange)
                        Button("권한 설정 열기") { recorder.openPrivacySettings() }
                    }
                }
                SettingsToggle("슬라이드가 바뀌면 자동 캡처", systemImage: "sparkles", isOn: $smartCapture)
                    .onChange(of: smartCapture) { _, on in
                        if on, autoDetectWindow, !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
                        recorder.windowCapture.smartChanged()
                    }
                SettingsToggle("녹음 중 작은 창 표시", systemImage: "pip",
                               detail: "화면 전체를 공유하면 상대에게도 보입니다.",
                               isOn: $recorder.showsFloatingPanel)
            }

            RecordingAlertSettings(alerts: recorder.alerts)
            Section("저전력 작업 모드") {
                SettingsToggle("배터리 사용 중 자동 전사 대기", systemImage: "battery.75percent",
                               isOn: $recorder.waitForPower)
                SettingsToggle("녹음 중 새 작업 대기", systemImage: "pause.circle",
                               isOn: $recorder.waitUntilRecorded)
                ResourceReadout()
            }

            Section("전화 자동 녹음") {
                SettingsToggle("전화 통화 감지 시 바로 녹음", systemImage: "phone.fill",
                               isOn: $phoneAutoRecord)
            }

            Section("시작") {
                SettingsToggle("로그인할 때 자동 실행", systemImage: "power",
                               detail: loginText, isOn: $loginOn)
                    .onChange(of: loginOn) { _, on in setLogin(on) }
                Button("로그인 항목 설정 열기") { SMAppService.openSystemSettingsLoginItems() }
            }

            Section {
                SettingsToggle("회의 시작 시 녹음 제안", systemImage: "waveform",
                               isOn: $detect)
                ForEach(MeetingWatcher.apps) { app in
                    AppToggle(app: app).disabled(!detect)
                }
                SettingsToggle("회의 종료 후 자동 정지", systemImage: "stop.circle",
                               isOn: $autoStop)
                    .disabled(!detect)
            } header: {
                Text("회의 감지")
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .tint(Theme.blue)
        .controlSize(.small)
        .frame(width: 520, height: 680)
    }

    private func setLogin(_ on: Bool) {
        if on != LoginItem.isOn {
            do {
                try LoginItem.set(on)
            } catch {
                loginText = "바꾸지 못했습니다: \(error.localizedDescription)"
                loginOn = LoginItem.isOn
                return
            }
        }
        loginOn = LoginItem.isOn
        loginText = LoginItem.statusText
    }
}

private struct RecordingAlertSettings: View {
    @ObservedObject var alerts: RecordingAlertMonitor

    var body: some View {
        Section("녹음 이상 알림") {
            SettingsToggle("무음 알림", systemImage: "speaker.slash",
                           isOn: $alerts.silenceEnabled)
            SettingsToggle("저장 공간과 남은 시간", systemImage: "externaldrive",
                           isOn: $alerts.diskEnabled)
            SettingsToggle("오디오 장치 변경 알림", systemImage: "headphones",
                           isOn: $alerts.deviceEnabled)
        }
    }
}

private struct ResourceReadout: View {
    @State private var reading = false
    @State private var summary: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("앱과 외부 작업의 CPU·메모리").fontWeight(.medium)
                Spacer()
                Button(reading ? "측정 중…" : "지금 측정") {
                    reading = true
                }.disabled(reading)
            }
            if let summary {
                Text(summary).font(.callout.monospacedDigit())
            }
        }
        .task(id: reading) {
            guard reading else { return }
            defer { reading = false }
            let start = await RunningCommands.shared.snapshot()
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let start, let end = await RunningCommands.shared.snapshot() else {
                summary = "사용량을 확인하지 못했습니다."
                return
            }
            summary = String(format: "합계  CPU %.1f%%  ·  %.1f MiB\n앱 본체  CPU %.1f%%  ·  %.1f MiB",
                             end.percentage(since: start), Double(end.memory) / 1_048_576,
                             end.app.percentage(since: start.app), Double(end.app.memory) / 1_048_576)
        }
    }
}

/// 제목과 설명을 한 행으로 묶고, 오른쪽에 스위치를 정렬한다.
private struct SettingsToggle: View {
    let title: String
    let systemImage: String
    let detail: String?
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, systemImage: String, detail: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.systemImage = systemImage
        self.detail = detail
        _isOn = isOn
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconBadge(systemImage: systemImage, tint: isOn && enabled ? Theme.blue : .secondary, size: 30)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Toggle(isOn: $isOn) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.body.weight(.medium))
                    if let detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.trailing, 12)
            }
        }
        .padding(.vertical, 6)
    }
}

private struct AppToggle: View {
    let app: MeetingWatcher.MeetingApp
    @AppStorage private var isOn: Bool

    init(app: MeetingWatcher.MeetingApp) {
        self.app = app
        _isOn = AppStorage(wrappedValue: app.enabledByDefault, app.key)
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(app.name)
            Text(app.id == "browser" ? "Chrome·Safari·Edge·웨일 등. 회의가 아닌 마이크 사용도 회의로 볼 수 있습니다." : app.prefixes.joined(separator: ", "))
        }
        .padding(.leading, 16)
    }
}
