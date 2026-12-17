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

    static var statusText: String {
        switch SMAppService.mainApp.status {
        case .enabled: "로그인하면 메뉴바에 자동으로 뜹니다. 앱을 다른 폴더로 옮겼다면 껐다가 다시 켜세요."
        case .requiresApproval: "시스템 설정 > 일반 > 로그인 항목에서 '회의 녹음기'를 허용해야 합니다."
        default: "로그인해도 자동으로 실행되지 않습니다."
        }
    }
}

struct SettingsView: View {
    @ObservedObject var recorder: Recorder
    @AppStorage(MeetingWatcher.enabledKey) private var detect = true
    @AppStorage(MeetingWatcher.autoStopKey) private var autoStop = true
    @AppStorage(MeetingWatcher.phoneAutoRecordKey) private var phoneAutoRecord = true
    @AppStorage(MeetingWindowCapture.autoDetectKey) private var autoDetectWindow = false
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
                Text("새 녹음과 백업은 선택한 위치에 저장합니다. 기존 녹음은 이동하지 않고 목록에서 계속 보여줍니다. 백업은 각 녹음의 저장 위치 아래 ‘백업’ 폴더에 30일 동안 보관됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("외장 디스크나 네트워크 위치를 쓰면 먼저 이 Mac에 녹음합니다. 종료 후 선택한 위치에 저장하지 못하면 Mac에 보관하고 녹음 목록에 표시합니다.")
                    .font(.caption).foregroundStyle(.secondary)
                if let message = recorder.storageMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
                if !recorder.canChangeStorage { Text("녹음·저장·편집·음성 전사가 끝나면 변경할 수 있습니다.").font(.caption).foregroundStyle(.secondary) }
            }
            Section("녹음") {
                SettingsToggle("내 마이크 함께 녹음", systemImage: "mic.fill",
                               detail: "내 목소리도 함께 저장합니다. 기본 켜짐.",
                               isOn: $recorder.includeMicrophone)
                    .disabled(recorder.isRecording || recorder.isSaving || recorder.isStarting)
                SettingsToggle("녹음 후 자동 전사", systemImage: "text.badge.checkmark",
                               detail: Transcriber.isAvailable
                                   ? "녹음이 끝나면 전사를 만듭니다. 기본 꺼짐."
                                   : "whisper-cli와 전사 모델을 설치하면 사용할 수 있습니다.",
                               isOn: $recorder.autoTranscribe)
                    .disabled(!Transcriber.isAvailable)
                if recorder.autoTranscribe {
                    Picker("자동 전사 트랙", selection: $recorder.autoTranscriptionTrack) {
                        ForEach(TranscriptionTrack.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                SettingsToggle("녹음 중 잠자기 방지", systemImage: "moon.zzz.fill",
                               detail: "녹음 중에만 자동 잠자기를 막습니다. 기본 켜짐. 변경은 즉시 반영되며, 덮개 닫기나 직접 선택한 잠자기는 막지 않습니다.",
                               isOn: $recorder.preventSleepWhileRecording)
                SettingsToggle("녹음 중 화면 켜 두기", systemImage: "display",
                               detail: "녹음 중 화면이 자동으로 꺼지지 않게 합니다. 기본 꺼짐. 화면을 켜 두면 배터리를 더 씁니다.",
                               isOn: $recorder.keepDisplayOnWhileRecording)
                    .disabled(!recorder.preventSleepWhileRecording)
            }

            Section("회의 화면 캡처") {
                SettingsToggle("회의 창 자동 인식", systemImage: "macwindow.badge.plus",
                               detail: "창을 고르지 않고 캡처하면 회의 앱의 창을 찾습니다. 화면 녹화 권한이 필요합니다. 기본 꺼짐.",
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
                SettingsToggle("녹음 중 작은 창 표시", systemImage: "pip",
                               detail: "녹음 상태와 캡처 버튼을 항상 위에 띄웁니다. 화면 전체를 공유하면 상대에게도 보일 수 있습니다. 기본 꺼짐.",
                               isOn: $recorder.showsFloatingPanel)
                Text("녹음 중 \(MeetingWindowCapture.shortcutLabel)로 선택한 창을 캡처합니다. 이미지는 긴 변 \(MeetingCaptureImage.maxEdge)픽셀 이내로 줄여 녹음 폴더에 저장합니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            RecordingAlertSettings(alerts: recorder.alerts)
            Section("저전력 작업 모드") {
                SettingsToggle("배터리 사용 중 자동 전사 대기", systemImage: "battery.75percent",
                               detail: "전원을 연결하면 자동으로 시작합니다. 배터리에서도 작업 큐의 ‘지금 시작’으로 한 건씩 처리할 수 있습니다.",
                               isOn: $recorder.waitForPower)
                SettingsToggle("녹음 중 새 작업 대기", systemImage: "pause.circle",
                               detail: "진행 중인 작업을 마친 뒤 새 전사와 회의록 작성은 녹음이 끝날 때까지 보류합니다.",
                               isOn: $recorder.waitUntilRecorded)
                Text("메모리가 부족하거나 녹음을 저장·복구하는 동안에는 새 작업이 자동으로 대기합니다. 작업별 처리 시간과 외부 프로세스의 최대 메모리는 작업 큐에서 확인할 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                ResourceReadout()
            }

            Section("전화 자동 녹음") {
                SettingsToggle("전화 통화 감지 시 바로 녹음", systemImage: "phone.fill",
                               detail: "앱 실행 중 통화를 감지하면 시작하고, 통화 종료 후 약 2~4초 안에 정지·저장합니다. 기본 켜짐.",
                               isOn: $phoneAutoRecord)
                Text("수동 정지한 통화는 다시 녹음하지 않습니다. Phone과 FaceTime을 함께 실행하면 자동 감지가 제한될 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("시작") {
                SettingsToggle("로그인할 때 자동 실행", systemImage: "power",
                               detail: loginText, isOn: $loginOn)
                    .onChange(of: loginOn) { _, on in setLogin(on) }
                Button("로그인 항목 설정 열기") { SMAppService.openSystemSettingsLoginItems() }
            }

            Section {
                SettingsToggle("회의 시작 시 녹음 제안", systemImage: "waveform",
                               detail: "선택한 회의 앱이 마이크를 쓰기 시작하면 알려줍니다.",
                               isOn: $detect)
                ForEach(MeetingWatcher.apps) { app in
                    AppToggle(app: app).disabled(!detect)
                }
                SettingsToggle("회의 종료 후 자동 정지", systemImage: "stop.circle",
                               detail: "회의가 끝나고 응답이 없으면 2분 뒤 녹음을 정지합니다.",
                               isOn: $autoStop)
                    .disabled(!detect)
            } header: {
                Text("회의 감지")
            } footer: {
                Text("마이크가 켜져 있는 동안만 어떤 앱이 쓰는지 2초마다 확인하며, 소리는 듣지 않습니다. 마이크가 꺼져 있을 때는 아무것도 하지 않습니다. 녹음은 제안 창에서 직접 눌러야 시작됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                           detail: "마이크가 30초, 시스템 소리가 1분 이상 조용하면 알립니다. 앱에서 끈 마이크는 제외합니다.",
                           isOn: $alerts.silenceEnabled)
            SettingsToggle("저장 공간과 남은 시간", systemImage: "externaldrive",
                           detail: "예상 녹음 시간이 30분, 10분, 5분, 2분 미만일 때 단계별로 알립니다.",
                           isOn: $alerts.diskEnabled)
            SettingsToggle("오디오 장치 변경 알림", systemImage: "headphones",
                           detail: "녹음 중 기본 입력 또는 출력 장치가 바뀌면 알려 줍니다.",
                           isOn: $alerts.deviceEnabled)
            Text("같은 종류의 알림은 한 녹음에 한 번만 표시합니다. 녹음은 계속됩니다.")
                .font(.caption).foregroundStyle(.secondary)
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
            Text("1초간 앱과 실행 중인 외부 작업을 합산합니다. CPU는 한 코어를 100%로 표시합니다.")
                .font(.caption).foregroundStyle(.secondary)
            Text("5초 평균 CPU 150% 또는 메모리 \(ProcessBudget.memoryLimit / 1_048_576) MiB를 넘으면 사용량이 가장 큰 외부 작업을 중단합니다. 녹음은 계속됩니다.")
                .font(.caption).foregroundStyle(.secondary)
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
    let detail: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, systemImage: String, detail: String, isOn: Binding<Bool>) {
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
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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
