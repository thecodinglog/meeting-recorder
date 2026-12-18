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
    @State private var showTranscription = false
    @State private var showSpeakers = false
    @State private var showMinutes = false
    @AppStorage("transcription.speakerEngine") private var speakerEngine = SpeakerEngine.ecapa.rawValue
    @AppStorage(TranscriptionEngine.key) private var asrEngine = TranscriptionEngine.whisper.rawValue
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
    private var speakerSummary: String {
        guard !notes.profiles.isEmpty else { return "화자 구분 없음" }
        return "\(notes.profiles.count)명 · " + notes.profiles.map(\.displayName).joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            CollapsibleSection("음성 전사", systemImage: "text.alignleft",
                               summary: transcriptionSummary(track: track, maxSpeakers: maxSpeakers, engine: speakerEngine, asr: asrEngine),
                               expanded: $showTranscription) {
                if let transcript = library.transcriptByFolder[recording.folder] {
                    Button("전사 열기") { NSWorkspace.shared.open(transcript) }
                }
                Button(notes.document == nil ? "전사 시작" : "다시 전사") {
                    recorder.transcribe(recording.folder, track: track, maxSpeakers: maxSpeakers == 0 ? nil : maxSpeakers)
                }
                    .disabled(busy || isQueued(.transcription) || !Transcriber.isAvailable)
            } status: {
                TranscriptionNotices()
            } detail: {
                TranscriptionTrackPicker(selection: $track, folders: [recording.folder])
                TranscriptionModelPicker()
                SpeakerOptions(maxSpeakers: $maxSpeakers)
            }
            if let document = notes.document {
                Divider()
                CollapsibleSection("화자 이름·역할", systemImage: "person.2", summary: speakerSummary,
                                   expanded: $showSpeakers) {
                } status: {
                    if document.microphoneSeparation == false {
                        Text("이 결과는 마이크 화자 구분을 끄고 작성했습니다. ‘나’ 한 명 표시는 자동 인원 추정 결과가 아닙니다.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if !document.warnings.isEmpty {
                        Text(document.warnings.joined(separator: "\n")).font(.caption).foregroundStyle(.orange)
                    }
                } detail: {
                    Text("현재 결과 · \(document.track.map { $0.rawValue + " · " } ?? "")\(document.transcriptionModel.map { $0 + " · " } ?? "")\(document.speakerEngine ?? "이전 전사 · 사용 모델 미기록")")
                        .font(.caption).foregroundStyle(.secondary)
                    speakerEditor
                    Button("화자 정보 저장") { notes.saveProfiles() }.disabled(busy || pending)
                }
            }
            Divider()
            CollapsibleSection("회의록 작성", systemImage: "doc.text", summary: minutesSummary(notes),
                               expanded: $showMinutes) {
                if let url = notes.minutesURL { Button("회의록 열기") { NSWorkspace.shared.open(url) } }
                if generating, let id = recorder.transcriptionQueue.current?.id {
                    Button("취소") { recorder.transcriptionQueue.cancelCurrent(id) }
                }
                MeetingMinutesButton(recorder: recorder, notes: notes, recordings: [recording],
                                     track: track, maxSpeakers: maxSpeakers)
            } status: {
                if notes.document == nil {
                    Text("전사가 없습니다.").font(.callout).foregroundStyle(.secondary)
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
                if let error = notes.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                if let message = notes.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            } detail: {
                MeetingGenerationSettings(notes: notes)
                MeetingHistoryButtons(library: library, notes: notes, recording: recording)
            }
        }.padding(20).card()
            .onChange(of: recording.folder) { _, _ in maxSpeakers = 0 }
            // 설정을 접어도 개인정보 가림을 유지하고, 화면을 떠날 때만 기본값으로 되돌린다.
            .onDisappear { notes.privacy.enabled = true }
    }

    @ViewBuilder private var speakerEditor: some View {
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
    }
}

/// 카드 제목. 모든 카드가 같은 아이콘 칸·글꼴·색을 써서 제목 글자가 같은 위치에서 시작한다.
struct SectionTitle: View {
    static let iconWidth: CGFloat = 20
    static let spacing: CGFloat = 8
    /// 제목 아래 요약을 제목 글자에 맞추는 들여쓰기.
    static let textInset: CGFloat = iconWidth + spacing

    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: Self.spacing) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: Self.iconWidth)
                .accessibilityHidden(true)
            Text(title).font(.headline)
        }
    }
}

/// 제목·한 줄 요약·실행 버튼만 보여 주고, 제목 줄 어디를 눌러도 상세 선택 항목을 펼치고 접는다.
/// 펼침 꺽쇠는 모든 카드에서 오른쪽 끝에 둔다. 경고나 진행 상황처럼 접혀 있어도 보여야 하는 내용은 status에 넣는다.
struct CollapsibleSection<Actions: View, Status: View, Detail: View>: View {
    let title: String
    let systemImage: String
    let summary: String
    @Binding var expanded: Bool
    let actions: Actions
    let status: Status
    let detail: Detail

    init(_ title: String, systemImage: String, summary: String = "", expanded: Binding<Bool>,
         @ViewBuilder actions: () -> Actions, @ViewBuilder status: () -> Status, @ViewBuilder detail: () -> Detail) {
        self.title = title
        self.systemImage = systemImage
        self.summary = summary
        _expanded = expanded
        self.actions = actions()
        self.status = status()
        self.detail = detail()
    }

    private func toggle() { withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button(action: toggle) {
                    VStack(alignment: .leading, spacing: 3) {
                        SectionTitle(title, systemImage: systemImage)
                        if !summary.isEmpty {
                            Text(summary).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.tail)
                                .padding(.leading, SectionTitle.textInset)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(expanded ? "접기" : "펼쳐서 상세 선택")
                .accessibilityLabel("\(title), \(expanded ? "접기" : "펼치기")")
                .accessibilityValue(summary)
                actions
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            }
            status
            if expanded {
                VStack(alignment: .leading, spacing: 10) { detail }
            }
        }
    }
}

/// 전사 설정 요약 · 예: 전체 트랙 · Cohere Transcribe 2 · 기존 ECAPA · 화자 수 자동
private func transcriptionSummary(track: TranscriptionTrack, maxSpeakers: Int, engine: String, asr: String) -> String {
    var parts = ["\(track.rawValue) 트랙", (TranscriptionEngine(rawValue: asr) ?? .whisper).title]
    if Transcriber.canSplitSpeakers {
        parts.append((SpeakerEngine(rawValue: engine) ?? .ecapa).title)
        parts.append(maxSpeakers == 0 ? "화자 수 자동" : "화자 최대 \(maxSpeakers)명")
    }
    return parts.joined(separator: " · ")
}

/// 회의록 설정 요약 · 예: Claude · 기본 모델 · 일반 회의
@MainActor private func minutesSummary(_ notes: MeetingNotesModel) -> String {
    let model = notes.model.isEmpty ? "기본 모델" : notes.models.first { $0.id == notes.model }?.title ?? notes.model
    var parts = [notes.provider.title, model, notes.templates.template(for: notes.templateID).name]
    if !notes.privacy.enabled { parts.append("가림 없이 원문 전송") }
    return parts.joined(separator: " · ")
}

/// 전사 도구나 선택한 화자 구분 도구가 없을 때 접혀 있어도 보이는 안내.
private struct TranscriptionNotices: View {
    @AppStorage("transcription.speakerEngine") private var speakerEngine = SpeakerEngine.ecapa.rawValue

    @AppStorage(TranscriptionEngine.key) private var asrEngine = TranscriptionEngine.whisper.rawValue

    var body: some View {
        if !Transcriber.isAvailable {
            if TranscriptionEngine.allCases.contains(where: Transcriber.isAvailable) {
                Text("선택한 전사 모델이 설치되어 있지 않습니다. 설치된 모델을 선택하세요.")
                    .font(.caption).foregroundStyle(.orange)
            } else {
                Text("전사 도구 설치가 필요합니다.").font(.caption).foregroundStyle(.secondary)
            }
        } else if Transcriber.canSplitSpeakers, !Transcriber.canUse(SpeakerEngine(rawValue: speakerEngine) ?? .ecapa) {
            Text("선택한 화자 구분 도구가 설치되어 있지 않습니다. 설치된 방식을 선택하세요.")
                .font(.caption).foregroundStyle(.orange)
        }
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

/// 앱 전체에 적용되는 음성 인식 모델 선택. 설치되지 않은 모델은 고를 수 없다.
struct TranscriptionModelPicker: View {
    @AppStorage(TranscriptionEngine.key) private var asrEngine = TranscriptionEngine.whisper.rawValue

    var body: some View {
        Picker("전사 모델", selection: $asrEngine) {
            ForEach(TranscriptionEngine.allCases) { engine in
                Text(engine.title).tag(engine.rawValue).disabled(!Transcriber.isAvailable(engine))
            }
        }.pickerStyle(.menu)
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
            Picker("전체 화자 수 상한", selection: $maxSpeakers) {
                Text(selectedEngine == .community1 ? "자동" : "자동 (최대 10명)").tag(0)
                ForEach(1...20, id: \.self) { Text("\($0)명").tag($0) }
            }.pickerStyle(.menu)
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
            Toggle("화면 캡처를 AI에 함께 보내 회의록에 반영", isOn: $notes.includeCaptures)
                .help("캡처한 슬라이드와 화면의 용어·수치로 회의록을 보완합니다. 캡처가 없으면 적용되지 않습니다.")
            Toggle("AI에 보내기 전에 개인정보를 가리고 내용 확인", isOn: $notes.privacy.enabled)
                .help("전화번호·이름 등을 가린 사본을 먼저 보여 주고, 확인한 내용만 보냅니다.")
        }
        .onChange(of: notes.provider) { _, _ in enteringCustomModel = false }
    }
}

struct BatchRecordingWorkflow: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var recorder: Recorder
    @ObservedObject var notes: MeetingNotesModel
    let recordings: [SavedRecording]
    @State private var maxSpeakers = 0
    @State private var track = TranscriptionTrack.full
    @State private var showTranscription = false
    @State private var showMinutes = false
    @AppStorage("transcription.speakerEngine") private var speakerEngine = SpeakerEngine.ecapa.rawValue
    @AppStorage(TranscriptionEngine.key) private var asrEngine = TranscriptionEngine.whisper.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("녹음 \(recordings.count)개 선택").font(.title2.bold())
            CollapsibleSection("음성 전사", systemImage: "text.alignleft",
                               summary: transcriptionSummary(track: track, maxSpeakers: maxSpeakers, engine: speakerEngine, asr: asrEngine),
                               expanded: $showTranscription) {
                Button("선택한 녹음 전사 시작") {
                    recorder.transcribe(recordings.map(\.folder), track: track, maxSpeakers: maxSpeakers == 0 ? nil : maxSpeakers)
                    if recorder.isTranscribing { openWindow(id: "transcriptions") }
                }.disabled(!recorder.canAddTranscriptions || !Transcriber.isAvailable)
            } status: {
                TranscriptionNotices()
            } detail: {
                TranscriptionTrackPicker(selection: $track, folders: recordings.map(\.folder))
                TranscriptionModelPicker()
                SpeakerOptions(maxSpeakers: $maxSpeakers)
            }
            Divider()
            CollapsibleSection("회의록 작성", systemImage: "doc.text", summary: minutesSummary(notes),
                               expanded: $showMinutes) {
                MeetingMinutesButton(recorder: recorder, notes: notes, recordings: recordings,
                                     track: track, maxSpeakers: maxSpeakers)
            } status: {
            } detail: {
                MeetingGenerationSettings(notes: notes)
            }
        }.padding(20).card()
            .onChange(of: recordings.map(\.id)) { _, _ in notes.privacy.enabled = true }
            .onDisappear { notes.privacy.enabled = true }
    }
}
