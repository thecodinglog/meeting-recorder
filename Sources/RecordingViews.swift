import AppKit
import SwiftUI

struct PlaybackPositionView<Content: View>: View {
    @ObservedObject var clock: PlaybackClock
    @ViewBuilder var content: (Double) -> Content

    var body: some View { content(clock.position) }
}

struct RecordingPlayerCard: View {
    @ObservedObject var library: RecordingLibrary
    let recorder: Recorder
    private var editingUnavailable: Bool { library.selected.map { recorder.hasPendingWork(in: $0.folder) } ?? false }
    var compact = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissMenuBarPanel) private var dismissMenuBarPanel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("녹음 다시 듣기", systemImage: "waveform").font(.caption.bold()).foregroundStyle(Theme.blue)
                Spacer()
                if compact {
                    Button("목록·편집") {
                        dismissMenuBarPanel()
                        openWindow(id: "recordings")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(Theme.blue)
                }
            }
            if library.selected != nil {
                HStack(spacing: 6) {
                    TextField("녹음 이름", text: $library.name)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await library.rename() } }
                        .accessibilityLabel("녹음 파일 이름")
                    Button { Task { await library.rename() } } label: {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.blue)
                    .help("입력한 이름으로 파일 이름 변경")
                    .disabled(library.name == library.selected?.title)
                }
                .disabled(editingUnavailable || library.isBusy)
                HStack(spacing: 10) {
                    Button { library.togglePlayback() } label: {
                        Image(systemName: library.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: compact ? 30 : 40)).foregroundStyle(Theme.blue)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(library.isPlaying ? "녹음 일시 정지" : "녹음 재생")
                    PlaybackPositionView(clock: library.clock) { position in
                        Slider(value: Binding(get: { position }, set: { library.scrub(to: $0) }),
                               in: 0...max(library.duration, 0.01), onEditingChanged: library.scrubbingChanged)
                            .accessibilityLabel("녹음 재생 위치")
                    }
                }
                .disabled(library.isBusy || library.isLoading || library.duration <= 0)
                HStack {
                    PlaybackPositionView(clock: library.clock) { Text(RecordingLibrary.time($0)) }
                    Spacer()
                    if library.isLoading { ProgressView().controlSize(.mini) }
                    Text(RecordingLibrary.time(library.duration))
                }
                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            } else {
                Text("녹음이 끝나면 여기서 바로 재생할 수 있어요.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if compact, let message = library.message {
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(compact ? 12 : 20)
        .card()
    }
}

struct RecordingsView: View {
    @ObservedObject var library: RecordingLibrary
    @ObservedObject var recorder: Recorder
    @ObservedObject var notes: MeetingNotesModel
    @State private var confirmTrim = false
    @State private var editing = false
    @Environment(\.openWindow) private var openWindow
    @State private var selection: Set<URL>
    @State private var query = ""

    init(library: RecordingLibrary, recorder: Recorder, initialEditing: Bool = false) {
        self.library = library
        self.recorder = recorder
        self.notes = recorder.notes
        _editing = State(initialValue: initialEditing)
        _selection = State(initialValue: Set([library.selected?.id].compactMap { $0 }))
    }

    var body: some View {
        NavigationSplitView {
            RecordingSidebar(library: library, selection: $selection, query: $query)
                .navigationSplitViewColumnWidth(min: 250, ideal: 300, max: 400)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if selection.count > 1 {
                        BatchRecordingWorkflow(recorder: recorder, notes: notes,
                            recordings: library.items.filter { selection.contains($0.id) })
                    } else if let selected = library.selected, selection.contains(selected.id) {
                        RecordingEditor(library: library, editing: $editing,
                                        editingUnavailable: recorder.hasPendingWork(in: selected.folder),
                                        apply: { confirmTrim = true })
                        MeetingWorkflowView(notes: notes, recorder: recorder, library: library, recording: selected)
                        Text("자르기 전 원본은 녹음 저장 위치의 ‘백업’ 폴더에 ZIP으로 30일 동안 보관됩니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ContentUnavailableView("녹음을 선택하세요", systemImage: "waveform",
                            description: Text("⌘ 키로 여러 녹음을, ⇧ 키로 연속된 녹음을 선택할 수 있습니다."))
                    }
                    if recorder.isTranscribing {
                        TranscriptionProgressView(source: recorder.transcribingSource?.lastPathComponent,
                            operation: recorder.transcriptionQueue.current?.request.kind.title ?? "작업",
                            queuedCount: max(0, recorder.transcribingCount - 1))
                    }
                    if let error = recorder.transcriptionError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        if let folder = recorder.transcriptionDiagnostics {
                            Button("진단 기록 열기") { NSWorkspace.shared.open(folder) }
                        }
                    }
                    if let message = recorder.message, message != recorder.transcriptionError {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                    }
                    if let message = library.message {
                        Label(message, systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(24)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 820, minHeight: 630)
        .toolbar {
            Button("작업 큐", systemImage: "list.bullet.rectangle") { openWindow(id: "transcriptions") }
        }
        .onAppear { library.isBrowsingRecordings = true }
        .task {
            await library.refresh()
            if selection.isEmpty, query.isEmpty, let id = library.selected?.id { selection = [id] }
            if notes.folder != library.selected?.folder { notes.load(library.selected) }
            await notes.refreshAccounts()
        }
        .task(id: selection) {
            guard selection.count == 1, let id = selection.first,
                  let item = library.items.first(where: { $0.id == id }) else {
                library.hideWaveform()
                return
            }
            if item.id != library.selected?.id { await library.select(item) }
            guard !Task.isCancelled else { return }
            library.requestWaveform()
        }
        .onChange(of: library.selected?.id) { _, id in
            editing = false
            if notes.folder != library.selected?.folder { notes.load(library.selected) }
            if query.isEmpty, selection.count <= 1, let id { selection = [id] }
        }
        .onDisappear {
            library.isBrowsingRecordings = false
            library.hideWaveform()
            notes.saveProfiles()
        }
        .confirmationDialog("개별 트랙도 같은 구간으로 자를까요?", isPresented: $confirmTrim, titleVisibility: .visible) {
            if library.hasOtherTracks {
                Button("전체 + 시스템·마이크 함께 자르기") { applyTrim(includingTracks: true) }
            }
            Button("전체 파일만 자르기") { applyTrim(includingTracks: false) }
            Button("취소", role: .cancel) {}
        } message: {
            Text("남길 구간: \(RecordingLibrary.time(library.trimStart)) – \(RecordingLibrary.time(library.trimEnd)). 원본은 먼저 압축 백업하고 30일 동안 보관합니다. 개별 트랙도 자르면 기존 회의록은 백업에 보관하고 다시 작성해야 합니다.")
        }
    }

    private func applyTrim(includingTracks: Bool) {
        Task {
            if await library.trim(includingTracks: includingTracks) { editing = false }
        }
    }
}

struct TranscriptionProgressView: View {
    let source: String?
    let operation: String
    let queuedCount: Int
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(operation) 중…", systemImage: "text.badge.plus")
                .font(.headline).foregroundStyle(Theme.blue)
            if let source { Text(source).font(.callout).lineLimit(2) }
            ProgressView().progressViewStyle(.linear).tint(Theme.blue)
                .accessibilityLabel("\(operation) 중")
            Text(queuedCount > 0 ? "\(queuedCount)개가 차례를 기다립니다." : "완료된 문서는 녹음 목록에서 열 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
            Button("작업 큐 보기") { openWindow(id: "transcriptions") }
        }
        .padding(16).card()
    }
}
