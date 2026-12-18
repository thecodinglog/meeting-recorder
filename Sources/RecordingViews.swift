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
                    .help("녹음 폴더와 전체 파일 이름 변경")
                    .disabled(!library.canApplyName)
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
    @State private var manageSpace = false
    @State private var showRecovery = false
    @State private var editing = false
    @Environment(\.openWindow) private var openWindow
    @State private var selection: Set<URL>
    @State private var query = ""
    @State private var contentOpacity = 1.0

    /// 선택이 바뀐 프레임은 살짝 흐리게 그리고 곧바로 원래대로 되돌려, 바뀐 내용이 툭 바뀌지 않고 부드럽게 나타나게 한다.
    private func softenTransition() {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { contentOpacity = 0.5 }
        DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.18)) { contentOpacity = 1 } }
    }

    init(library: RecordingLibrary, recorder: Recorder, initialEditing: Bool = false) {
        self.library = library
        self.recorder = recorder
        self.notes = recorder.notes
        _editing = State(initialValue: initialEditing)
        _selection = State(initialValue: Set([library.selected?.id].compactMap { $0 }))
    }

    var body: some View {
        NavigationSplitView {
            RecordingSidebar(library: library, selection: $selection, query: $query, queue: recorder.transcriptionQueue)
                .navigationSplitViewColumnWidth(min: 250, ideal: 300, max: 400)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let message = library.message {
                        Label(message, systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if selection.count > 1 {
                        BatchRecordingWorkflow(recorder: recorder, notes: notes,
                            recordings: library.items.filter { selection.contains($0.id) })
                    } else if let selected = library.selected, selection.contains(selected.id) {
                        RecordingEditor(library: library, editing: $editing,
                                        editingUnavailable: recorder.hasPendingWork(in: selected.folder),
                                        apply: { confirmTrim = true })
                        if !editing {
                            if !library.captures.isEmpty {
                                MeetingCaptureList(library: library, recording: selected,
                                                   editingUnavailable: recorder.hasPendingWork(in: selected.folder))
                                    .id(selected.id)
                            }
                            TranscriptPlaybackView(library: library, notes: notes, recording: selected, libraryQuery: query)
                                .id(selected.id)
                        }
                        MeetingWorkflowView(notes: notes, recorder: recorder, library: library, recording: selected)
                    } else {
                        ContentUnavailableView("녹음을 선택하세요", systemImage: "waveform")
                    }
                    if let reason = recorder.transcriptionQueue.waitingReason {
                        Label(reason, systemImage: "pause.circle").foregroundStyle(.secondary)
                    } else if recorder.isTranscribing {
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
                }
                .opacity(contentOpacity)
                .padding(24)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
                .background(OverlayScroller())
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 820, minHeight: 630)
        .toolbar {
            if let item = library.selected, selection == [item.id], library.minutesFolders.contains(item.folder) {
                Menu("회의록 내보내기", systemImage: "square.and.arrow.up") {
                    ForEach(MinutesExport.allCases, id: \.self) { format in
                        Button(format.label + "…") { Task { await library.exportMinutes(format, recording: item) } }
                    }
                }
                .help("회의록 내보내기")
                .disabled(library.isBusy || recorder.isSaving || recorder.isRecording || !library.canModify(item))
            }
            Button("복구함", systemImage: "arrow.counterclockwise.circle") { showRecovery = true }
                .disabled(library.isBusy || recorder.isSaving || recorder.isRecording)
                .help("중단된 녹음 복구와 외장 디스크 저장 재시도")
            Button("저장 공간", systemImage: "internaldrive") { manageSpace = true }
                .disabled(library.isBusy || recorder.isSaving || recorder.isRecording)
            Button("작업 큐", systemImage: "list.bullet.rectangle") { openWindow(id: "transcriptions") }
        }
        .sheet(isPresented: $manageSpace) { RecordingSpaceView(library: library) }
        .sheet(isPresented: $showRecovery) { RecordingRecoveryView(recorder: recorder, library: library) }
        .onAppear { library.isBrowsingRecordings = true }
        .task {
            await library.refresh()
            if selection.isEmpty, query.isEmpty, let id = library.selected?.id { selection = [id] }
            if notes.folder != library.selected?.folder { notes.load(library.selected) }
            if !LaunchMode.isCheck, notes.statuses.isEmpty { await notes.refreshAccounts() }
        }
        .task(id: selection) {
            guard selection.count == 1, let id = selection.first,
                  let item = library.items.first(where: { $0.id == id }) else {
                library.hideWaveform()
                return
            }
            if item.id != library.selected?.id { library.beginSelection(item) }
            await library.loadSelection()
            guard !Task.isCancelled else { return }
            library.requestWaveform()
        }
        .onChange(of: selection) { _, ids in
            softenTransition()
            // 작업이 시작되기 전 한 프레임 동안 빈 안내가 그려지지 않도록, 고른 녹음을 바로 화면에 올린다.
            guard ids.count == 1, let id = ids.first, id != library.selected?.id,
                  let item = library.items.first(where: { $0.id == id }) else { return }
            library.beginSelection(item)
        }
        .onChange(of: library.selected) { old, updated in
            guard old?.id != updated?.id else { return }
            editing = false
            if notes.folder != library.selected?.folder { notes.load(library.selected) }
            if let old, let updated, old.folderNumber != nil, old.folderNumber == updated.folderNumber,
               old.folder.deletingLastPathComponent() == updated.folder.deletingLastPathComponent() {
                query = ""
                selection = [updated.id]
            } else if query.isEmpty, selection.count <= 1, let id = updated?.id { selection = [id] }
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
            Text("\(RecordingLibrary.time(library.trimStart)) – \(RecordingLibrary.time(library.trimEnd)) 구간을 남깁니다. 기존 전사·화자 정보·회의록·축소본은 원본과 함께 백업에 30일 동안 보관됩니다. 편집 후 전사와 회의록을 다시 작성하세요.")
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
            SectionTitle("\(operation) 중…", systemImage: "text.badge.plus")
            if let source { Text(source).font(.callout).lineLimit(2) }
            ProgressView().progressViewStyle(.linear).tint(Theme.blue)
                .accessibilityLabel("\(operation) 중")
            Text(queuedCount > 0 ? "\(queuedCount)개가 차례를 기다립니다." : "완료된 문서는 녹음 목록에서 열 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
            Button("작업 큐 보기") { openWindow(id: "transcriptions") }
        }
        .padding(20).card()
    }
}

/// 스크롤바가 생기고 사라질 때 내용 폭이 바뀌어 화면 전체가 흔들리지 않도록,
/// 감싼 스크롤 뷰의 스크롤바를 마우스 연결 여부나 시스템 설정과 상관없이 내용 위에 겹쳐 그린다.
private struct OverlayScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.apply() }

    final class Probe: NSView {
        private var observer: NSObjectProtocol?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            guard observer == nil else { return }
            // 시스템이 스크롤바 방식을 바꾸면 스크롤 뷰가 먼저 따라간 뒤 다시 겹침 방식으로 돌린다.
            observer = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in DispatchQueue.main.async { self?.apply() } }
        }

        override func layout() {
            super.layout()
            apply()
        }

        func apply() {
            guard let scrollView = enclosingScrollView, scrollView.scrollerStyle != .overlay else { return }
            scrollView.scrollerStyle = .overlay
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
