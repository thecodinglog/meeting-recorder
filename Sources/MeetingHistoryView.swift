import SwiftUI

struct MeetingHistoryButtons: View {
    @ObservedObject var library: RecordingLibrary
    @ObservedObject var notes: MeetingNotesModel
    let recording: SavedRecording
    @State private var showingVersions = false
    @State private var showingEvents = false

    var body: some View {
        if notes.minutesURL != nil, let metadata = notes.minutesMetadata {
            Text(metadata.summary).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        HStack {
            Button("회의록 버전 관리…") { showingVersions = true }
            Button("AI 전송 이력…") { showingEvents = true }
        }
        .sheet(isPresented: $showingVersions) {
            MeetingVersionsView(library: library, notes: notes, recording: recording)
        }
        .sheet(isPresented: $showingEvents) {
            MeetingEventsView(recording: recording)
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
            Text("이전 버전은 녹음 폴더에 최대 \(MeetingMinutesHistory.limit)개, 총 \(MeetingMinutesHistory.maxMiB) MiB까지 보관합니다.")
                .font(.caption).foregroundStyle(.secondary)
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
                } else {
                    Text("다시 작성하면 지금 회의록을 이전 버전으로 확인할 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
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

private struct MeetingEventsView: View {
    let recording: SavedRecording
    @Environment(\.dismiss) private var dismiss
    @State private var events: [MeetingTransmissionLog.Event] = []
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("AI 전송 이력").font(.headline)
                Text(recording.title).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("새로 고침") { Task { await load() } }.disabled(loading)
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("이 녹음의 최근 \(MeetingTransmissionLog.limit)건을 보관합니다. 요청 본문과 응답 내용은 이력에 저장하지 않습니다.")
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if events.isEmpty {
                ContentUnavailableView("기록된 요청이 없습니다", systemImage: "clock")
            } else {
                List(events) { event in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(event.kind.rawValue).fontWeight(.medium)
                            Text(event.outcome.rawValue)
                            Spacer()
                            Text(event.started.formatted(date: .abbreviated, time: .standard)).monospacedDigit()
                        }
                        Text("\(event.provider.title) · \(event.model) · \(event.privacy.title)" + (event.images.map { " · 캡처 \($0)장" } ?? ""))
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(.vertical, 5).textSelection(.enabled)
                }
            }
            Text("부분 요약도 개별 요청으로 기록합니다. 응답 미확인·요청 실패·취소 상태에서도 내용이 전송됐을 수 있습니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20).frame(width: 640, height: 460)
        .task(priority: .utility) { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            events = try await MeetingTransmissionLog.open(in: recording.folder)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
