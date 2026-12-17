import SwiftUI

struct MeetingHistoryButtons: View {
    @ObservedObject var library: RecordingLibrary
    @ObservedObject var notes: MeetingNotesModel
    let recording: SavedRecording
    @State private var showingVersions = false

    var body: some View {
        if notes.minutesURL != nil, let metadata = notes.minutesMetadata {
            Text(metadata.summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        Button("회의록 버전 관리…") { showingVersions = true }
            .sheet(isPresented: $showingVersions) {
                MeetingVersionsView(library: library, notes: notes, recording: recording)
            }
    }
}

private struct MeetingVersionsView: View {
    @ObservedObject var library: RecordingLibrary
    @ObservedObject var notes: MeetingNotesModel
    let recording: SavedRecording
    @Environment(\.dismiss) private var dismiss
    @State private var history: MeetingMinutesHistory?
    @State private var loadedRevision: UUID?
    @State private var selection: UUID?
    @State private var comparing = false
    @State private var confirmRestore = false
    @State private var restoring = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("회의록 버전 관리").font(.headline)
                Text(recording.title).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction).disabled(restoring)
            }
            if let history {
                versions(history)
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
                Button("다시 불러오기") { Task { await load() } }
            }
        }
        // 내용이 적을 때 머리글이 가운데로 내려가지 않도록 위쪽에 붙인다.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(20).frame(width: 730, height: 540)
        .interactiveDismissDisabled(restoring)
        .task(id: library.documentRevision, priority: .utility) {
            guard !restoring else { return }
            if let loadedRevision, library.documentChanges(since: loadedRevision)?.contains(recording.folder) == false {
                self.loadedRevision = library.documentRevision
            } else {
                await load()
            }
        }
    }

    @ViewBuilder
    private func versions(_ history: MeetingMinutesHistory) -> some View {
        let all = [history.current].compactMap { $0 } + history.previous
        if all.isEmpty {
            ContentUnavailableView("저장된 회의록이 없습니다", systemImage: "doc.text")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Picker("작성 버전", selection: $selection) {
                ForEach(all) { item in
                    let label = history.previous.firstIndex(where: { $0.id == item.id }).map { "이전 \($0 + 1)" } ?? "현재"
                    Text("\(label) · \(item.metadata.summary)").tag(Optional(item.id))
                }
            }
            .disabled(restoring)
            if let version = all.first(where: { $0.id == selection }) {
                let older = version.id != history.current?.id
                if !history.previous.isEmpty {
                    HStack {
                        if older, history.current != nil {
                            Toggle("현재와 변경 내용 비교", isOn: $comparing)
                            if comparing { Text("− 이전 줄   + 현재 줄").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button("이 버전 복원…") { confirmRestore = true }
                            .disabled(!older || restoring || error != nil || library.isBusy || library.isLoading ||
                                      library.selected != recording || recording.transcriptOutdated || !library.canModify(recording))
                    }
                    .alert("선택한 회의록을 복원할까요?", isPresented: $confirmRestore) {
                        Button("취소", role: .cancel) {}
                        Button("복원") { restore(version.id, history: history) }
                    } message: {
                        Text("현재 회의록은 이전 버전으로 보관합니다. 전사와 화자 정보는 그대로 유지합니다.")
                    }
                }
                let compare = older && comparing && history.current != nil
                MeetingVersionPreview(text: version.text, current: compare ? history.current?.text : nil)
                    .id(PreviewID(id: version.id, comparing: compare))
            }
        }
    }

    private struct PreviewID: Hashable { let id: UUID; let comparing: Bool }

    private func load() async {
        let revision = library.documentRevision
        do {
            let data = try await MeetingMinutesHistory.open(in: recording.folder)
            try Task.checkCancellation()
            guard revision == library.documentRevision else { return }
            loadedRevision = revision
            confirmRestore = false
            history = data
            selection = data.previous.first?.id ?? data.current?.id
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func restore(_ id: UUID, history: MeetingMinutesHistory) {
        restoring = true
        Task {
            defer { restoring = false }
            do {
                try await library.withTranscriptEdit(recording) {
                    let output = try await history.restore(id, recording: recording)
                    await library.refreshDocument(at: output)
                    notes.refreshMinutes(in: recording.folder)
                    library.message = "선택한 버전으로 회의록을 복원했습니다."
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct MeetingVersionPreview: View {
    let text: String
    let current: String?
    @State private var pages: [String]?

    var body: some View {
        Group {
            if let pages { MeetingPreviewPages(pages: pages) }
            else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(priority: .utility) {
            pages = try? await MeetingMinutesPreview.pages(for: text, comparingWith: current)
        }
    }
}
