import SwiftUI
import AppKit

/// 목록의 문서·폴더 버튼은 같은 크기, 테두리, hover/pressed 상태를 사용한다.
struct DocumentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverButton(configuration: configuration)
    }
    private struct HoverButton: View {
        let configuration: ButtonStyle.Configuration
        @State private var hovered = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label.font(.system(size: 12, weight: .medium))
                .foregroundStyle(enabled ? Color.primary : Color.secondary)
                .frame(width: 28, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(configuration.isPressed ? 0.23 : hovered ? 0.16 : 0.06)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(hovered ? 0.35 : 0.15)))
                .contentShape(RoundedRectangle(cornerRadius: 6))
                .onHover { hovered = $0 }
                .animation(.easeOut(duration: 0.1), value: hovered)
        }
    }
}

struct MeetingWorkflowView: View {
    @ObservedObject var notes: MeetingNotesModel
    @ObservedObject var recorder: Recorder
    @ObservedObject var library: RecordingLibrary
    let recording: SavedRecording
    @State private var maxSpeakers = 0
    @State private var track = TranscriptionTrack.full
    private var busy: Bool { !recorder.canAddTranscriptions || library.isBusy }
    private var pending: Bool { recorder.hasPendingWork(in: recording.folder) }
    private func isQueued(_ kind: TranscriptionQueue.Kind) -> Bool {
        recorder.transcriptionQueue.items.contains {
            $0.source == recording.folder && $0.request.kind == kind && $0.status.isPending
        }
    }
    private var generating: Bool {
        let current = recorder.transcriptionQueue.current
        return current?.source == recording.folder && current?.request.kind == .minutes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Label("1. 음성 전사", systemImage: "waveform").font(.headline)
                Text("선택한 트랙을 이 Mac에서 전사합니다. 다시 전사하면 이 녹음의 전사 문서를 갱신합니다.")
                    .font(.caption).foregroundStyle(.secondary)
                TranscriptionTrackPicker(selection: $track, folders: [recording.folder])
                SpeakerOptions(maxSpeakers: $maxSpeakers)
                HStack {
                    Button(notes.document == nil ? "전사 시작" : "다시 전사") {
                        recorder.transcribe(recording.folder, track: track, maxSpeakers: maxSpeakers == 0 ? nil : maxSpeakers)
                    }
                        .disabled(busy || isQueued(.transcription) || !Transcriber.isAvailable)
                    if let transcript = library.transcriptByFolder[recording.folder] {
                        Button("전사 열기") { NSWorkspace.shared.open(transcript) }
                    }
                    if !Transcriber.isAvailable { Text("전사 도구 설치가 필요합니다.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Label("2. 회의록 작성", systemImage: "doc.text").font(.headline)
                if let document = notes.document {
                    Text("현재 결과 · \(document.track.map { $0.rawValue + " · " } ?? "")\(document.speakerEngine ?? "이전 전사 · 사용 모델 미기록")")
                        .font(.caption).foregroundStyle(.secondary)
                    if document.microphoneSeparation == false {
                        Text("이 결과는 마이크 화자 구분을 끄고 작성했습니다. ‘나’ 한 명 표시는 자동 인원 추정 결과가 아닙니다.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Text("화자를 확인해 이름과 역할을 입력하세요. 자동 분리는 틀릴 수 있으며, 비워 둔 정보는 추측하지 않습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach($notes.profiles) { $profile in
                        let sample = notes.samples[profile.id]
                        let active = library.speakerSample?.speaker == profile.id
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                if let sample {
                                    Button { library.playSample(sample) } label: {
                                        Image(systemName: active ? "stop.fill" : "play.fill")
                                            .foregroundStyle(active ? Theme.blue : Color.primary)
                                    }
                                        .buttonStyle(DocumentButtonStyle()).help(active ? "화자 재생 정지" : "이 화자 발화 듣기 (최대 8초)")
                                        .accessibilityLabel("\(profile.id) \(active ? "재생 정지" : "발화 듣기")")
                                        .disabled(library.isLoading)
                                }
                                Text(profile.id).font(.subheadline.bold()).frame(minWidth: 55, alignment: .leading)
                                TextField("이름", text: $profile.name).accessibilityLabel("\(profile.id) 이름").disabled(pending)
                                TextField("역할 · 예: 진행, 개발", text: $profile.role).accessibilityLabel("\(profile.id) 역할").disabled(pending)
                            }.textFieldStyle(.roundedBorder)
                            if active, let playback = library.speakerSample {
                                PlaybackPositionView(clock: library.clock) { position in
                                    HStack {
                                        Label(library.isPreparingSample ? "\(profile.id) 재생 준비 중" : "\(profile.id) 재생 중", systemImage: "waveform")
                                        Text("\(RecordingLibrary.time(position)) / \(RecordingLibrary.time(playback.end))")
                                            .monospacedDigit()
                                    }.font(.caption.bold()).foregroundStyle(Theme.blue)
                                    ProgressView(value: min(max(position - playback.start, 0), playback.end - playback.start),
                                                 total: playback.end - playback.start).tint(Theme.blue)
                                }
                            }
                            if let sample {
                                Text("\(RecordingLibrary.time(sample.start))  \(sample.text)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }.padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(active ? Theme.blue.opacity(0.1) : Color.clear))
                    }
                    Button("화자 정보 저장") { notes.saveProfiles() }.disabled(busy || pending)
                    if !document.warnings.isEmpty {
                        Text(document.warnings.joined(separator: "\n")).font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text(notes.privacy.enabled ? "먼저 전사한 뒤 외부 AI에 보낼 내용을 확인하세요." : "회의록 작성을 선택하면 이 녹음을 먼저 전사합니다.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                MeetingGenerationSettings(notes: notes)
                HStack {
                    MeetingMinutesButton(recorder: recorder, notes: notes, recordings: [recording],
                                         track: track, maxSpeakers: maxSpeakers)
                    if let url = notes.minutesURL { Button("회의록 열기") { NSWorkspace.shared.open(url) } }
                    if generating, let id = recorder.transcriptionQueue.current?.id {
                        Button("취소") { recorder.transcriptionQueue.cancelCurrent(id) }
                    }
                }
                if generating {
                    ProgressView(recorder.transcriptionQueue.progress).progressViewStyle(.linear)
                } else if notes.minutesURL != nil {
                    Label(notes.freshness.title, systemImage: notes.isCurrent ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.callout.bold()).foregroundStyle(notes.isCurrent ? Color.green : Color.orange)
                    if let warning = notes.freshness.warning {
                        Text("\(warning) 전사와 화자를 확인한 뒤 회의록을 다시 작성할 수 있습니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                MeetingHistoryButtons(library: library, notes: notes, recording: recording)
                if let error = notes.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                if let message = notes.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
        }.padding(20).card()
            .onChange(of: recording.folder) { _, _ in maxSpeakers = 0 }
    }
}

private struct TranscriptionTrackPicker: View {
    @Binding var selection: TranscriptionTrack
    let folders: [URL]

    var body: some View {
        let choices = TranscriptionTrack.availableTracks(in: folders)
        Picker("전사할 트랙", selection: $selection) {
            ForEach(choices, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 350)
        .onChange(of: choices, initial: true) { _, available in
            if !available.contains(selection) { selection = .full }
        }
    }
}

private struct SpeakerOptions: View {
    @Binding var maxSpeakers: Int
    @AppStorage("transcription.speakerEngine") private var speakerEngine = SpeakerEngine.ecapa.rawValue
    private var selectedEngine: SpeakerEngine { SpeakerEngine(rawValue: speakerEngine) ?? .ecapa }

    var body: some View {
        if Transcriber.canSplitSpeakers {
            Picker("화자 구분 방식", selection: $speakerEngine) {
                ForEach(SpeakerEngine.allCases) { engine in
                    Text(engine.title).tag(engine.rawValue).disabled(!Transcriber.canUse(engine))
                }
            }.pickerStyle(.menu)
            if !Transcriber.canUse(selectedEngine) {
                Text("선택한 화자 구분 도구가 설치되어 있지 않습니다. 설치된 방식을 선택하세요.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Picker("전체 화자 수 상한", selection: $maxSpeakers) {
                Text(selectedEngine == .community1 ? "자동" : "자동 (최대 10명)").tag(0)
                ForEach(1...20, id: \.self) { Text("\($0)명").tag($0) }
            }.pickerStyle(.menu)
            Text("새로 추가하는 전사 작업에 적용됩니다.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct MeetingGenerationSettings: View {
    @ObservedObject var notes: MeetingNotesModel
    @State private var enteringCustomModel = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("작성할 AI", selection: $notes.provider) {
                    ForEach(MeetingLLMProvider.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).frame(maxWidth: 260)
                Button { Task { await notes.refreshAccounts() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(DocumentButtonStyle()).help("설치와 로그인 상태 다시 확인")
                    .accessibilityLabel("AI 연결 다시 확인").disabled(notes.checking)
                if notes.checking { ProgressView().controlSize(.small) }
            }
            ForEach(notes.statuses) { status in
                Label("\(status.provider.title) · \(status.detail)", systemImage: status.ready ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.caption).foregroundStyle(status.ready ? Color.secondary : Color.orange)
            }
            Picker("모델", selection: Binding(get: {
                if enteringCustomModel { return "__custom__" }
                return notes.model.isEmpty || notes.models.contains(where: { $0.id == notes.model }) ? notes.model : "__custom__"
            }, set: { value in
                enteringCustomModel = value == "__custom__"
                if !enteringCustomModel {
                    if notes.provider == .codex { notes.codexModel = value } else { notes.claudeModel = value }
                }
            })) {
                Text("기본 모델 (자동)").tag("")
                ForEach(notes.models) { Text($0.title).tag($0.id) }
                Divider()
                Text("직접 입력…").tag("__custom__")
            }.pickerStyle(.menu)
                .accessibilityLabel("회의록 작성 모델 선택")
            if enteringCustomModel || (!notes.model.isEmpty && !notes.models.contains(where: { $0.id == notes.model })) {
                TextField("모델 이름", text: notes.provider == .codex ? $notes.codexModel : $notes.claudeModel)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("사용자 지정 회의록 모델")
            }
            if notes.provider == .codex, let error = notes.modelListError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            MeetingTemplatePicker(notes: notes)
            TextField("추가 요청 · 예: 일정과 담당자 중심으로 정리", text: $notes.extraRequest, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...3)
            Toggle("이번 작성에 선택한 녹음의 책갈피 시각과 메모 포함", isOn: $notes.includeBookmarks)
            Toggle("화면 캡처를 AI에 함께 보내 회의록에 반영", isOn: $notes.includeCaptures)
                .help("캡처한 슬라이드와 화면의 용어·수치로 회의록을 보완합니다. 캡처가 없으면 적용되지 않습니다.")
            Toggle("AI에 보내기 전에 개인정보를 가리고 내용 확인", isOn: $notes.privacy.enabled)
                .help("전화번호·이름 등을 가린 사본을 먼저 보여 주고, 확인한 내용만 보냅니다.")
            Text("회의록 작성 시 전사, 화자 정보, 템플릿과 추가 요청을 선택한 AI(\(notes.provider.title))로 보냅니다. 책갈피 메모와 화면 캡처는 각 옵션을 켠 경우에만 보냅니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: notes.provider) { _, _ in enteringCustomModel = false }
        .onDisappear { notes.includeBookmarks = false; notes.privacy.enabled = true }
    }
}

struct BatchRecordingWorkflow: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var recorder: Recorder
    @ObservedObject var notes: MeetingNotesModel
    let recordings: [SavedRecording]
    @State private var maxSpeakers = 0
    @State private var track = TranscriptionTrack.full

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("녹음 \(recordings.count)개 선택").font(.title2.bold())
            TranscriptionTrackPicker(selection: $track, folders: recordings.map(\.folder))
            SpeakerOptions(maxSpeakers: $maxSpeakers)
            Button("선택한 녹음 전사 시작") {
                recorder.transcribe(recordings.map(\.folder), track: track, maxSpeakers: maxSpeakers == 0 ? nil : maxSpeakers)
                if recorder.isTranscribing { openWindow(id: "transcriptions") }
            }.disabled(!recorder.canAddTranscriptions || !Transcriber.isAvailable)
            Divider()
            MeetingGenerationSettings(notes: notes)
            Text(notes.privacy.enabled ? "전사가 없는 녹음은 먼저 전사하세요. 미리보기에서 녹음별로 전송할 내용을 확인할 수 있습니다." : "전사가 필요한 녹음은 먼저 전사한 뒤 회의록을 작성합니다.")
                .font(.caption).foregroundStyle(.secondary)
            MeetingMinutesButton(recorder: recorder, notes: notes, recordings: recordings,
                                 track: track, maxSpeakers: maxSpeakers)
        }.padding(20).card()
            .onChange(of: recordings.map(\.id)) { _, _ in notes.includeBookmarks = false; notes.privacy.enabled = true }
    }
}
