import AppKit
import SwiftUI

struct MeetingManagementButton: View {
    @ObservedObject var library: RecordingLibrary
    let recorder: Recorder
    let recordings: [SavedRecording]
    @State private var showing = false

    var body: some View {
        Button("프로젝트 · 할 일", systemImage: "checklist") { showing = true }
            .disabled(library.isBusy)
            .sheet(isPresented: $showing) {
                MeetingManagementView(library: library, recorder: recorder, targets: Set(recordings.map(\.id)))
            }
    }
}

private struct MeetingManagementView: View {
    private enum Mode { case tasks, projects, search }
    private struct Refresh: Equatable {
        let revision: UUID?
        let saving: Bool
    }

    @ObservedObject var library: RecordingLibrary
    let recorder: Recorder
    let targets: Set<URL>
    @Environment(\.dismiss) private var dismiss
    @AppStorage("minutes.myName") private var myName = ""
    @State private var entries: [MeetingManagementEntry] = []
    @State private var projects = [String]()
    @State private var mode = Mode.tasks
    @State private var loadedRevision: UUID?
    @State private var project: String?
    @State private var assignment = ""
    @State private var onlyMine = false
    @State private var hideDone = false
    @State private var loading = true
    @State private var saving = false
    @State private var message: String?
    @State private var error: String?
    @State private var reminder: ReminderRequest?
    @State private var comparing = false

    private struct ReminderRequest: Identifiable {
        let recording: SavedRecording
        let task: MeetingTask
        var id: String { task.id }
    }

    private var filtered: [MeetingManagementEntry] {
        var visible = entries.filter { project == nil || $0.project == project }
        if mode == .tasks {
            visible = visible.filter { entry in
                entry.summary.tasks.contains { matches($0, in: entry) }
            }
        }
        return visible
    }

    private func matches(_ task: MeetingTask, in entry: MeetingManagementEntry) -> Bool {
        (!hideDone || !entry.state.completed.contains(task.id)) && (!onlyMine || task.belongs(to: myName))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("프로젝트 · 할 일").font(.title2.bold())
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            }
            HStack {
                Picker("보기", selection: $mode) {
                    Text("할 일").tag(Mode.tasks)
                    Text("프로젝트").tag(Mode.projects)
                    Text("통합 검색").tag(Mode.search)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 300)
                Spacer()
                Picker("분류", selection: $project) {
                    Text("모든 프로젝트").tag(nil as String?)
                    Text("미분류").tag(Optional(""))
                    ForEach(projects, id: \.self) { name in Text(name).tag(Optional(name)) }
                }.frame(maxWidth: 280)
            }
            if mode == .projects {
                assignmentControls
                HStack {
                    Button("이전 회의와 비교…", systemImage: "doc.on.doc") { comparing = true }
                        .disabled(loading || saving || candidates.count < 2)
                    Text("위에서 프로젝트를 고른 뒤 비교할 회의록 두 건을 선택하세요.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if mode == .tasks {
                HStack {
                    Toggle("내 할 일만", isOn: $onlyMine)
                    TextField("회의록에 쓰인 내 이름", text: $myName)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                    Spacer()
                    Toggle("완료 숨기기", isOn: $hideDone)
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
            if entries.contains(where: { $0.issue != nil }) {
                Text("읽지 못한 항목이 있습니다. 프로젝트에서 해당 녹음의 안내를 확인하세요.")
                    .foregroundStyle(.orange).font(.caption)
            }
            if mode == .search, library.underMemoryPressure {
                ContentUnavailableView("프로젝트 검색 대기 중", systemImage: "memorychip",
                                       description: Text("메모리 여유가 생기면 다시 검색할 수 있습니다."))
            } else if mode == .search, loadedRevision != nil {
                MeetingProjectSearchView(entries: entries, project: project, revision: library.documentRevision,
                                         transcripts: library.transcriptByFolder, minutes: library.minutesFolders,
                                         open: open, taskRow: taskRow)
                    .disabled(loading || saving || library.isBusy || loadedRevision != library.documentRevision)
            } else {
                content
            }
            if mode == .tasks {
                Text("회의록 ‘후속 할 일’ 표를 모았습니다. 내 할 일은 입력한 이름 또는 ‘나’가 담당한 항목입니다. 완료 표시는 이 앱에만 저장됩니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(22)
        .frame(minWidth: 680, idealWidth: 760, minHeight: 480, idealHeight: 570)
        .interactiveDismissDisabled(saving)
        .sheet(isPresented: $comparing) {
            MeetingComparisonView(recorder: recorder, notes: recorder.notes, recordings: candidates)
        }
        // 첫 조회 중 새 작업이 완료돼도 조회를 끝내고 달라진 행만 보충한다.
        .task(id: Refresh(revision: loadedRevision == nil ? nil : library.documentRevision, saving: saving),
              priority: .utility) {
            if !saving { await reload() }
        }
        .onDisappear {
            entries.removeAll()
            projects.removeAll()
            loadedRevision = nil
            loading = true
        }
        .alert(item: $reminder) { request in
            Alert(title: Text("미리 알림에 추가할까요?"),
                  message: Text("‘\(request.task.title)’과 회의 제목, 담당자, 기한, 근거 시각을 기본 목록에 복사합니다."),
                  primaryButton: .default(Text("추가")) { Task { await export(request) } },
                  secondaryButton: .cancel(Text("취소")))
        }
    }

    private var candidates: [SavedRecording] {
        guard let project, !project.isEmpty else { return [] }
        return entries.filter { $0.project == project && !$0.recording.transcriptOutdated &&
            library.minutesFolders.contains($0.id) }.map(\.recording)
    }

    @ViewBuilder private var content: some View {
        let rows = filtered
        let showProjects = mode == .projects
        if loading && loadedRevision == nil {
            ProgressView("회의록을 확인하고 있습니다…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if rows.isEmpty {
            ContentUnavailableView(showProjects ? "해당 프로젝트의 녹음이 없습니다" : "표시할 할 일이 없습니다",
                                   systemImage: showProjects ? "folder" : "checklist",
                                   description: Text(showProjects ? "선택한 녹음에 프로젝트 이름을 지정하세요." :
                                     "필터를 바꾸거나 회의록에 작업, 담당자, 기한 열이 있는 표를 추가하세요."))
        } else {
            List(rows) { entry in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button(entry.recording.title) { open(entry.recording) }
                            .buttonStyle(.link).font(.headline).lineLimit(1)
                        Text(entry.recording.createdAt, style: .date).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(entry.project.isEmpty ? "미분류" : entry.project)
                            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        if library.minutesFolders.contains(entry.id) {
                            Button("회의록 열기") {
                                NSWorkspace.shared.open(entry.id.appendingPathComponent(MeetingDocuments.minutesName))
                            }.controlSize(.small)
                        }
                    }
                    if showProjects {
                        if let issue = entry.issue { Text(issue).font(.caption).foregroundStyle(.red) }
                        ForEach(entry.summary.decisions.indices, id: \.self) { i in
                            Text("• " + entry.summary.decisions[i]).textSelection(.enabled)
                        }
                    } else {
                        ForEach(entry.summary.tasks.filter { matches($0, in: entry) }) { task in
                            taskRow(task, entry)
                        }
                    }
                }.padding(.vertical, 6)
            }
            .disabled(loading || saving || library.isBusy)
        }
    }

    private var assignmentControls: some View {
        HStack {
            Text("선택한 녹음 \(targets.count)개")
            TextField("프로젝트 이름", text: $assignment)
                .textFieldStyle(.roundedBorder)
            if !projects.isEmpty {
                Menu("목록") {
                    ForEach(projects, id: \.self) { name in Button(name) { assignment = name } }
                }.fixedSize()
            }
            Button("지정") { assign(assignment) }
                .disabled(assignment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("분류 해제") { assign("") }
        }.disabled(loading || saving || library.isBusy || targets.isEmpty)
    }

    private func taskRow(_ task: MeetingTask, _ entry: MeetingManagementEntry) -> some View {
        let done = entry.state.completed.contains(task.id)
        let exported = entry.state.exported.contains(task.id)
        let overdue = !done && (task.due.map { $0 < Calendar.current.startOfDay(for: Date()) } ?? false)
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { done }, set: { value in
                update(task, in: entry.recording, completed: value)
            })) { Text(task.title).strikethrough(done) }.toggleStyle(.checkbox)
            Spacer()
            Text(task.owner).foregroundStyle(.secondary)
            Text(overdue ? "\(task.deadline) · 기한 지남" : task.deadline)
                .foregroundStyle(overdue ? Color.red : Color.secondary)
            if let seconds = task.seconds {
                Button(RecordingLibrary.time(seconds), systemImage: "play.fill") {
                    open(entry.recording, at: seconds)
                }.controlSize(.small).help("할 일을 언급한 시각 3초 전부터 재생")
            }
            Button(exported ? "추가됨" : "미리 알림…") {
                reminder = ReminderRequest(recording: entry.recording, task: task)
            }.controlSize(.small).disabled(done || exported)
        }.disabled(entry.issue != nil)
    }

    private func reload() async {
        let revision = library.documentRevision
        guard revision != loadedRevision else { return }
        loading = true
        do {
            // 연이어 완료된 작업은 마지막으로 화면에 반영한 시점부터 한 번에 갱신한다.
            if loadedRevision != nil { try await Task.sleep(for: .milliseconds(250)) }
            guard library.documentRevision == revision, !saving else { return }
            let changes = loadedRevision.flatMap { library.documentChanges(since: $0) }
            let rows = try await MeetingManagementEntry.load(library.items, minutes: library.minutesFolders,
                                                               reusing: entries, changedFolders: changes)
            try Task.checkCancellation()
            guard library.documentRevision == revision || loadedRevision == nil, !saving else { return }
            if loadedRevision == nil {
                let defaults = Set(rows.filter { targets.contains($0.id) }.map(\.project))
                assignment = defaults.count == 1 ? defaults.first ?? "" : ""
            }
            entries = rows
            refreshProjects()
            loadedRevision = revision
            loading = library.documentRevision != revision
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func refreshProjects() {
        projects = Set(entries.map(\.project).filter { !$0.isEmpty }).sorted()
        if let project, !project.isEmpty, !projects.contains(project) { self.project = nil }
    }

    private func checkWritable(_ recording: SavedRecording) throws {
        guard !library.isBusy, library.items.contains(recording),
              library.canModifyRecording?(recording.folder) != false,
              !RecordingRecovery.isPending(in: recording.folder) else {
            throw RecordingError.invalid("‘\(recording.title)’의 작업이 끝나면 다시 시도하세요.")
        }
    }

    private func assign(_ name: String) {
        message = nil
        error = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var count = 0
        do {
            for index in entries.indices where targets.contains(entries[index].id) {
                try checkWritable(entries[index].recording)
                try MeetingProject.assign(trimmed, in: entries[index].id)
                entries[index].project = trimmed
                count += 1
            }
            project = trimmed
        } catch { self.error = error.localizedDescription }
        message = "녹음 \(targets.count)개 중 \(count)개의 분류를 저장했습니다."
        refreshProjects()
    }

    private func update(_ task: MeetingTask, in recording: SavedRecording, completed: Bool? = nil) {
        error = nil
        message = nil
        do {
            try checkWritable(recording)
            guard let index = entries.firstIndex(where: { $0.id == recording.id }) else { return }
            var state = try MeetingTaskState.load(in: recording.folder)
            if let completed {
                if completed { state.completed.insert(task.id) }
                else { state.completed.remove(task.id) }
            } else {
                state.exported.insert(task.id)
            }
            try state.save(in: recording.folder)
            entries[index].state = state
        } catch { self.error = error.localizedDescription }
    }

    private func export(_ request: ReminderRequest) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try checkWritable(request.recording)
            try await MeetingTaskReminders.add(request.task, recording: request.recording)
            update(request.task, in: request.recording)
            message = "미리 알림 기본 목록에 추가했습니다."
        } catch { self.error = error.localizedDescription }
    }

    private func open(_ recording: SavedRecording, at seconds: Double? = nil) {
        guard !library.isBusy, library.items.contains(recording) else { return }
        dismiss()
        Task {
            if library.selected?.id != recording.id { await library.select(recording) }
            guard library.selected?.id == recording.id else { return }
            NotificationCenter.default.post(name: RecordingSidebar.showRecording, object: recording.folder)
            guard let seconds else { return }
            let start = seconds - recording.mainOffset
            guard seconds >= floor(recording.mainOffset), start < library.duration else {
                library.message = "이 근거 시각이 현재 녹음의 재생 구간을 벗어납니다."
                return
            }
            library.pause()
            library.seek(to: max(0, start - 3))
            library.togglePlayback()
        }
    }
}
