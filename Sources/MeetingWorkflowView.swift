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
    let unavailable: Bool
    @State private var enteringCustomModel = false
    @State private var maxRemoteSpeakers = 0
    @State private var maxMicrophoneSpeakers = 0
    @AppStorage("transcription.speakerEngine") private var speakerEngine = SpeakerEngine.ecapa.rawValue
    @AppStorage("transcription.splitMicrophone") private var splitMicrophone = false
    private var selectedEngine: SpeakerEngine { SpeakerEngine(rawValue: speakerEngine) ?? .ecapa }
    private var busy: Bool { unavailable || recorder.isTranscribing || library.isBusy || notes.isGenerating }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Label("1. 음성 전사", systemImage: "waveform").font(.headline)
                Text("녹음을 글로 옮기고 목소리별로 나눕니다. 전사는 이 Mac에서 처리합니다.")
                    .font(.caption).foregroundStyle(.secondary)
                if Transcriber.canSplitSpeakers {
                    Picker("화자 구분 방식", selection: $speakerEngine) {
                        ForEach(SpeakerEngine.allCases) { engine in
                            Text(engine.title).tag(engine.rawValue).disabled(!Transcriber.canUse(engine))
                        }
                    }.pickerStyle(.menu).disabled(busy)
                    if !Transcriber.canUse(selectedEngine) {
                        Text("선택한 화자 구분 도구가 설치되어 있지 않습니다. 설치된 방식을 선택하세요.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Picker("상대방 수 상한", selection: $maxRemoteSpeakers) {
                        Text(selectedEngine == .community1 ? "자동" : "자동 (최대 10명)").tag(0)
                        ForEach(1...20, id: \.self) { Text("\($0)명").tag($0) }
                    }.pickerStyle(.menu).disabled(busy)
                    Text("내 마이크를 제외한 상대방 수입니다. 전체 4~5명이면 3~4명을 선택하세요. 불확실한 발화는 미확인으로 남깁니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("마이크 화자 구분 (대면 회의)", isOn: $splitMicrophone).disabled(busy)
                    if splitMicrophone {
                        Picker("마이크 화자 수 상한", selection: $maxMicrophoneSpeakers) {
                            Text(selectedEngine == .community1 ? "자동" : "자동 (최대 10명)").tag(0)
                            ForEach(1...20, id: \.self) { Text("\($0)명").tag($0) }
                        }.pickerStyle(.menu).disabled(busy)
                    }
                    Text(splitMicrophone
                         ? "참석자를 ‘현장 화자1, 2…’로 구분합니다. 마이크 화자 수에는 본인도 포함하세요."
                         : "마이크 화자 구분이 꺼져 있어 마이크 발화 전체를 ‘나’로 표시합니다. 대면 회의라면 켜세요.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("설정 변경은 ‘다시 전사’부터 적용됩니다.").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(notes.document == nil ? "전사 시작" : "다시 전사") {
                        recorder.transcribe(recording.folder, maxRemoteSpeakers: maxRemoteSpeakers == 0 ? nil : maxRemoteSpeakers,
                                            maxMicrophoneSpeakers: maxMicrophoneSpeakers == 0 ? nil : maxMicrophoneSpeakers)
                    }
                        .disabled(busy || !Transcriber.isAvailable)
                    if let transcript = MeetingDocuments.transcriptURL(in: recording.folder) {
                        Button("전사 열기") { NSWorkspace.shared.open(transcript) }
                    }
                    if !Transcriber.isAvailable { Text("전사 도구 설치가 필요합니다.").font(.caption).foregroundStyle(.secondary) }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Label("2. 회의록 작성", systemImage: "doc.text").font(.headline)
                if let document = notes.document {
                    Text("현재 결과 · \(document.speakerEngine ?? "이전 전사 · 사용 모델 미기록")")
                        .font(.caption).foregroundStyle(.secondary)
                    if document.microphoneSeparation == false {
                        Text("이 결과는 마이크 화자 구분을 끄고 작성했습니다. ‘나’ 한 명 표시는 자동 인원 추정 결과가 아닙니다.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Text("화자를 확인해 이름과 역할을 입력하세요. 자동 분리는 틀릴 수 있으며, 비워 둔 정보는 추측하지 않습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach($notes.profiles) { $profile in
                        let sample = document.sample(for: profile.id)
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
                                        .disabled(unavailable || library.isLoading)
                                }
                                Text(profile.id).font(.subheadline.bold()).frame(minWidth: 55, alignment: .leading)
                                TextField("이름", text: $profile.name).accessibilityLabel("\(profile.id) 이름")
                                TextField("역할 · 예: 진행, 개발", text: $profile.role).accessibilityLabel("\(profile.id) 역할")
                            }.textFieldStyle(.roundedBorder)
                            if active, let playback = library.speakerSample {
                                HStack {
                                    Label(library.isPreparingSample ? "\(profile.id) 재생 준비 중" : "\(profile.id) 재생 중", systemImage: "waveform")
                                    Text("\(RecordingLibrary.time(library.position)) / \(RecordingLibrary.time(playback.end))")
                                        .monospacedDigit()
                                }.font(.caption.bold()).foregroundStyle(Theme.blue)
                                ProgressView(value: min(max(library.position - playback.start, 0), playback.end - playback.start),
                                             total: playback.end - playback.start).tint(Theme.blue)
                            }
                            if let sample {
                                Text("\(RecordingLibrary.time(sample.start))  \(sample.text)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }.padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(active ? Theme.blue.opacity(0.1) : Color.clear))
                    }.disabled(notes.isGenerating || recorder.isTranscribing)
                    Button("화자 정보 저장") { notes.saveProfiles() }.disabled(busy)
                    if !document.warnings.isEmpty {
                        Text(document.warnings.joined(separator: "\n")).font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Text("전사가 완료되면 화자 이름·역할을 입력하고 회의록을 만들 수 있습니다.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Picker("작성할 AI", selection: $notes.provider) {
                        ForEach(MeetingLLMProvider.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).frame(maxWidth: 260)
                    Button { Task { await notes.refreshAccounts() } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(DocumentButtonStyle()).help("설치와 로그인 상태 다시 확인")
                        .accessibilityLabel("AI 연결 다시 확인").disabled(notes.checking)
                    if notes.checking { ProgressView().controlSize(.small) }
                }.disabled(notes.isGenerating)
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
                }.pickerStyle(.menu).disabled(notes.isGenerating)
                    .accessibilityLabel("회의록 작성 모델 선택")
                if enteringCustomModel || (!notes.model.isEmpty && !notes.models.contains(where: { $0.id == notes.model })) {
                    TextField("모델 이름", text: notes.provider == .codex ? $notes.codexModel : $notes.claudeModel)
                        .textFieldStyle(.roundedBorder).disabled(notes.isGenerating)
                        .accessibilityLabel("사용자 지정 회의록 모델")
                }
                if notes.provider == .codex, let error = notes.modelListError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                TextField("추가 요청 · 예: 일정과 담당자 중심으로 정리", text: $notes.extraRequest, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...3).disabled(notes.isGenerating)
                Text("설치된 Codex·Claude의 기존 구독 로그인을 사용합니다. 회의록 작성 시 전사와 화자 정보가 선택한 AI로 전달됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(notes.minutesURL == nil ? "회의록 작성" : "회의록 다시 작성") {
                        notes.generate { library.refreshTranscripts() }
                    }.buttonStyle(.borderedProminent)
                        .disabled(busy || notes.document?.segments.isEmpty != false || notes.selectedStatus?.ready != true)
                    if let url = notes.minutesURL { Button("회의록 열기") { NSWorkspace.shared.open(url) } }
                    if notes.isGenerating { Button("취소") { notes.cancel() } }
                }
                if notes.isGenerating {
                    ProgressView(notes.progress).progressViewStyle(.linear)
                } else if notes.minutesURL != nil, !notes.isCurrent {
                    Text("전사 또는 화자 정보가 바뀌었습니다. 최신 정보로 회의록을 다시 작성하세요.")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let error = notes.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                if let message = notes.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
        }.padding(20).card()
            .onChange(of: notes.provider) { _, _ in enteringCustomModel = false }
            .onChange(of: recording.folder) { _, _ in maxRemoteSpeakers = 0; maxMicrophoneSpeakers = 0 }
    }
}
