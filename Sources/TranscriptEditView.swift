import SwiftUI

struct TranscriptEditTarget: Identifiable {
    let id = UUID()
    let document: TranscriptDocument
    let index: Int?
}

struct TranscriptEditView: View {
    @ObservedObject var library: RecordingLibrary
    @ObservedObject var notes: MeetingNotesModel
    let recording: SavedRecording
    let target: TranscriptEditTarget
    @Environment(\.dismiss) private var dismiss
    @State private var dictionary = CorrectionDictionary()
    @State private var project = ""
    @State private var source = ""
    @State private var replacement = ""
    @State private var projectOnly = false
    @State private var text = ""
    @State private var speaker = ""
    @State private var selection: TextSelection?
    @State private var changes: [TranscriptChange]?
    @State private var included = Set<Int>()
    @State private var message: String?
    @State private var error: String?
    @State private var busy = false

    private var segment: Transcriber.Segment? {
        target.index.map { target.document.segments[$0] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(segment != nil ? "발화 수정" : changes != nil ? "교정 미리보기" : "교정 사전").font(.title2.bold())
            if let segment {
                entryEditor(segment)
            } else if let changes {
                preview(changes)
            } else {
                dictionaryEditor
            }
            if let message { Text(message).foregroundStyle(.secondary).font(.callout) }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            Divider()
            HStack {
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                if let segment, let index = target.index {
                    Button("발화 저장") {
                        do {
                            let change = try TranscriptChange.edit(target.document, index: index, text: text, speaker: speaker)
                            save([change])
                        } catch { self.error = error.localizedDescription }
                    }
                    .disabled(text == segment.text && speaker == segment.speaker)
                    .buttonStyle(.borderedProminent)
                } else if let changes {
                    Button("사전으로") { self.changes = nil; error = nil }
                    Button("선택한 \(included.count)개 적용") {
                        save(changes.filter { included.contains($0.id) })
                    }.buttonStyle(.borderedProminent).disabled(included.isEmpty)
                } else {
                    Button("교정 미리보기") { previewChanges() }
                        .buttonStyle(.borderedProminent).disabled(dictionary.applicable(to: project).isEmpty)
                }
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .padding(24).frame(width: 580)
        .onAppear {
            if let segment { text = segment.text; speaker = segment.speaker }
            do { project = try MeetingProject.load(in: recording.folder) }
            catch { self.error = error.localizedDescription }
        }
    }

    @ViewBuilder private func entryEditor(_ segment: Transcriber.Segment) -> some View {
        HStack {
            Text(RecordingLibrary.time(max(0, segment.start - recording.mainOffset))).monospacedDigit()
            TextField("화자", text: $speaker).textFieldStyle(.roundedBorder)
            Menu("기존 화자") {
                ForEach(notes.profiles) { profile in
                    Button(profile.name.isEmpty ? profile.id : "\(profile.id) · \(profile.displayName)") { speaker = profile.id }
                }
            }.fixedSize().disabled(notes.profiles.isEmpty)
        }
        TextEditor(text: $text, selection: $selection)
            .padding(6).frame(height: 120)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            .onChange(of: selection) { _, selection in
                guard let selection, case let .selection(range) = selection.indices, !range.isEmpty,
                      range.lowerBound >= text.startIndex, range.upperBound <= text.endIndex else { return }
                source = String(text[range])
            }
        Text("발화에서 단어를 선택하면 아래 사전의 원래 표현에 들어갑니다. 교정할 내용을 확인하고 등록하세요.")
            .font(.caption).foregroundStyle(.secondary)
        registration
    }

    private var registration: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("원래 표현", text: $source)
                Image(systemName: "arrow.right")
                TextField("바꿀 표현", text: $replacement)
            }.textFieldStyle(.roundedBorder)
            HStack {
                Picker("범위", selection: $projectOnly) {
                    Text("전체 공통").tag(false)
                    if !project.isEmpty { Text("프로젝트 · \(project)").tag(true) }
                }.frame(maxWidth: 310)
                Spacer()
                Button("사전에 등록") {
                    do {
                        try dictionary.register(source, as: replacement, project: projectOnly ? project : "")
                        message = "사전에 등록했습니다. 전사에는 교정 미리보기에서 선택한 항목만 반영합니다."
                        error = nil
                        source = ""
                        replacement = ""
                    } catch { self.error = error.localizedDescription }
                }.disabled(source.isEmpty || replacement.isEmpty)
            }
        }
    }

    @ViewBuilder private var dictionaryEditor: some View {
        Text("현재 녹음에 적용할 사전입니다. 같은 표현은 프로젝트 사전을 우선합니다. 표현을 누르면 수정할 수 있습니다.")
            .foregroundStyle(.secondary).font(.callout)
        registration
        let visible = dictionary.rules.filter { $0.project.isEmpty || $0.project == project }
        List(visible) { rule in
            HStack {
                Button {
                    source = rule.source
                    replacement = rule.replacement
                    projectOnly = !rule.project.isEmpty
                } label: {
                    HStack {
                        Text(rule.source)
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text(rule.replacement).fontWeight(.medium)
                        Spacer()
                        Text(rule.project.isEmpty ? "전체 공통" : rule.project).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Button(role: .destructive) {
                    do { try dictionary.remove(rule); message = nil; error = nil }
                    catch { self.error = error.localizedDescription }
                } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless).accessibilityLabel("\(rule.source) 삭제")
            }
        }
        .frame(height: 220)
        .overlay { if visible.isEmpty { Text("등록한 표현이 없습니다.").foregroundStyle(.secondary) } }
    }

    @ViewBuilder private func preview(_ changes: [TranscriptChange]) -> some View {
        HStack {
            Text("교정할 발화 \(changes.count)개").font(.headline)
            Spacer()
            Button("전체 선택") { included = Set(changes.map(\.id)) }
            Button("선택 해제") { included = [] }
        }
        List(changes) { change in
            Toggle(isOn: Binding(get: { included.contains(change.id) }, set: { value in
                if value { included.insert(change.id) } else { included.remove(change.id) }
            })) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(RecordingLibrary.time(max(0, change.before.start - recording.mainOffset))) · \(change.before.speaker)")
                        .font(.caption.bold())
                    Text(change.before.text).foregroundStyle(.secondary)
                    Text(change.after.text).foregroundStyle(Theme.blue)
                }.padding(.vertical, 5)
            }.toggleStyle(.checkbox)
        }
        .frame(height: 290)
        .overlay { if changes.isEmpty { Text("교정할 표현이 없습니다.").foregroundStyle(.secondary) } }
        Text("전사 원본을 보관합니다. 수정된 전사를 회의록에 반영하려면 회의록을 다시 작성하세요.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func previewChanges() {
        busy = true
        message = nil
        error = nil
        Task(priority: .utility) {
            defer { busy = false }
            do {
                let updated = try await dictionary.preview(target.document, project: project)
                included = Set(updated.map(\.id))
                changes = updated
            } catch { self.error = error.localizedDescription }
        }
    }

    private func save(_ changes: [TranscriptChange]) {
        busy = true
        error = nil
        Task(priority: .utility) {
            defer { busy = false }
            do {
                try await library.withTranscriptEdit(recording) {
                    guard notes.folder == recording.folder,
                          try MeetingProject.load(in: recording.folder) == project else {
                        throw RecordingError.invalid("녹음이나 프로젝트가 변경되었습니다. 다시 열어 주세요.")
                    }
                    let file = try await TranscriptEdit.save(changes, document: target.document, profiles: notes.profiles,
                                                             recording: recording)
                    await library.refreshDocument(at: file)
                    notes.load(library.selected, persistChanges: false)
                    library.message = "전사 \(changes.count)개 발화를 수정했습니다. 전사 원본은 그대로 보관했습니다."
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
