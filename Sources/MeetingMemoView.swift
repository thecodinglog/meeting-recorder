import SwiftUI

struct MeetingMemoView: View {
    @ObservedObject var library: RecordingLibrary
    let recording: SavedRecording
    @State private var saved: MeetingMemo?
    @State private var editing = false
    @State private var error: String?
    @State private var reloadID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("녹음 메모 · 태그", systemImage: "note.text").font(.headline)
                Spacer()
                if let saved {
                    Button(saved.isEmpty ? "메모 · 태그 추가…" : "편집…") { editing = true }
                        .disabled(library.isBusy || library.isLoading || !library.canModify(recording))
                } else if error == nil {
                    ProgressView().controlSize(.small)
                }
                if error != nil || saved != nil {
                    Button { reloadID = UUID() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(DocumentButtonStyle()).help("메모와 태그 다시 불러오기")
                        .accessibilityLabel("메모와 태그 다시 불러오기")
                }
            }
            if let saved {
                if !saved.tags.isEmpty {
                    Text(verbatim: saved.tagLine).font(.callout).foregroundStyle(Theme.blue).textSelection(.enabled)
                }
                if !saved.text.isEmpty {
                    Text(verbatim: saved.text).lineLimit(4).textSelection(.enabled)
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
        }
        .padding(16).card()
        .task(id: reloadID, priority: .utility) {
            do {
                let memo = try await MeetingMemo.open(in: recording.folder)
                try Task.checkCancellation()
                saved = memo
                error = nil
            } catch {
                if !Task.isCancelled {
                    saved = nil
                    self.error = "녹음 메모를 읽지 못했습니다. \(error.localizedDescription)"
                }
            }
        }
        .sheet(isPresented: $editing) {
            if let saved {
                MeetingMemoEditor(recording: recording, original: saved) { draft in
                    guard !library.isBusy, !library.isLoading, library.selected == recording, library.canModify(recording) else {
                        throw RecordingError.invalid("녹음 작업을 마친 뒤 다시 저장하세요.")
                    }
                    if saved != draft {
                        try draft.save(for: recording, replacing: saved)
                        self.saved = draft
                        library.memoDidChange(in: recording.folder)
                    }
                    editing = false
                }
            }
        }
    }
}

private struct MeetingMemoEditor: View {
    let recording: SavedRecording
    let save: (MeetingMemo) throws -> Void
    @State private var text: String
    @State private var tags: String
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(recording: SavedRecording, original: MeetingMemo, save: @escaping (MeetingMemo) throws -> Void) {
        self.recording = recording
        self.save = save
        _text = State(initialValue: original.text)
        _tags = State(initialValue: original.tagLine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(recording.title).font(.headline).lineLimit(2)
            Text("녹음 메모")
            TextEditor(text: $text)
                .font(.body).padding(6).background(.background, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("녹음 메모")
            HStack {
                Text("메모와 태그는 녹음 폴더에 저장하며 AI에 보내지 않습니다.")
                Spacer()
                Text("\(text.count) / \(MeetingMemo.textLimit)").monospacedDigit()
            }.font(.caption).foregroundStyle(.secondary)
            TextField("태그 · 예시 #주간회의 #예산", text: $tags, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...3)
            Text("태그는 공백이나 쉼표로 구분하세요. 녹음 목록과 프로젝트에서 검색할 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장") {
                    do { try save(MeetingMemo(text: text, tagInput: tags)) }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 580, height: 420)
    }
}
