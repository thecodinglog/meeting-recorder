import AppKit
import SwiftUI

struct RecordingSidebar: View {
    static let showRecording = Notification.Name("showRecordingInLibrary")

    @ObservedObject var library: RecordingLibrary
    @Binding var selection: Set<URL>
    @Binding var query: String
    private let queue: TranscriptionQueue?
    @StateObject private var overview: RecordingQueueOverview
    @State private var ordering = RecordingFavorite.Ordering()
    @State private var index = RecordingSearchIndex()
    @State private var hits: [RecordingSearchHit] = []
    @State private var finished: SearchRequest?
    @State private var searchError: String?
    @State private var removal: [SavedRecording] = []
    @State private var confirmRemoval = false
    @State private var removalError: String?

    init(library: RecordingLibrary, selection: Binding<Set<URL>>, query: Binding<String>,
         queue: TranscriptionQueue? = nil) {
        self.library = library
        _selection = selection
        _query = query
        self.queue = queue
        _overview = StateObject(wrappedValue: RecordingQueueOverview(queue: queue))
    }

    private struct SearchRequest: Equatable {
        let text: String
        let revision: UUID
        let paused: Bool
    }

    private var request: SearchRequest {
        SearchRequest(text: query.trimmingCharacters(in: .whitespacesAndNewlines),
                      revision: library.documentRevision, paused: library.underMemoryPressure)
    }

    private var visibleRows: [RecordingSearchHit] {
        if !request.text.isEmpty, request.paused { return ordering.rows([], matching: nil) }
        return ordering.rows(library.items, matching: !request.text.isEmpty && finished != nil ? hits : nil)
    }

    private var searching: Bool { !request.text.isEmpty && (request.paused || finished != request) }

    private func requestRemoval(_ ids: Set<URL>) {
        let targets = library.items.filter { ids.contains($0.id) }
        guard !searching, targets.count == ids.count, library.canRemove(targets) else {
            removalError = "녹음·저장·전사 중인 항목이나 다른 저장 위치를 포함하는 폴더는 제외하고 다시 선택하세요."
            return
        }
        removal = targets
        confirmRemoval = true
    }

    private func moveToTrash() {
        let targets = removal
        Task {
            let moved = await library.moveToTrash(targets)
            if moved.count != targets.count { removalError = library.message }
            selection.subtract(moved)
            if !moved.isEmpty, selection.isEmpty, query.isEmpty, let id = library.selected?.id {
                selection = [id]
            }
            removal = []
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("이름·날짜·메모·태그·전사·회의록", text: $query).textFieldStyle(.plain)
                    .accessibilityLabel("녹음 이름·날짜·메모·태그·전사·회의록 검색")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("검색 지우기")
                }
            }.padding(10)
            Divider()
            List(visibleRows, id: \.recording.id, selection: $selection) { hit in
                row(hit.recording, source: hit.source)
            }
            .contextMenu(forSelectionType: URL.self) { ids in
                if ids.count == 1, let item = library.items.first(where: { ids.contains($0.id) }) {
                    favoriteButton(item)
                }
                if !ids.isEmpty {
                    Button("휴지통으로 이동", systemImage: "trash", role: .destructive) { requestRemoval(ids) }
                }
            }
            .onDeleteCommand { if !selection.isEmpty { requestRemoval(selection) } }
            .disabled(library.isBusy || searching)
            .overlay {
                if !request.text.isEmpty {
                    if request.paused {
                        Text("메모리가 부족해 검색을 잠시 멈췄습니다. 여유가 생기면 다시 검색합니다.")
                            .font(.callout).foregroundStyle(.secondary).padding()
                    } else if finished != request {
                        ProgressView().controlSize(.small).accessibilityLabel("녹음 검색 중")
                    } else if hits.isEmpty {
                        Text(searchError ?? "검색 결과가 없습니다.").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            HStack {
                Button { Task { await library.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                    .help("녹음 목록 새로 고침").accessibilityLabel("녹음 목록 새로 고침")
                    .disabled(library.isBusy)
                Button(role: .destructive) { requestRemoval(selection) } label: {
                    Label(selection.count > 1 ? "\(selection.count)개 삭제" : "삭제", systemImage: "trash")
                }
                .help("선택한 녹음 폴더를 휴지통으로 이동합니다.")
                .disabled(selection.isEmpty || library.isBusy || searching)
                Spacer()
                Button("백업 폴더") { library.openBackups() }
            }.padding(12)
        }
        .confirmationDialog("녹음 \(removal.count)개를 휴지통으로 옮길까요?",
                            isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("휴지통으로 이동", role: .destructive) { moveToTrash() }
            Button("취소", role: .cancel) { removal = [] }
        } message: {
            let titles = removal.prefix(4).map { "‘\($0.title)’" }.joined(separator: ", ")
            let more = removal.count > 4 ? " 외 \(removal.count - 4)개" : ""
            Text("\(titles)\(more)\n녹음 폴더 안의 오디오, 전사, 회의록과 기타 파일을 모두 옮깁니다. 별도 ZIP 백업과 가져오기 전 외부 원본은 유지됩니다.")
        }
        .alert("일부 녹음을 옮길 수 없습니다", isPresented: Binding(
            get: { removalError != nil }, set: { if !$0 { removalError = nil } })) {
            Button("확인") { removalError = nil }
        } message: {
            Text(removalError ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.showRecording)) { notification in
            guard let folder = notification.object as? URL else { return }
            query = ""
            selection = [folder]
        }
        .task(id: request) { [current = request] in
            searchError = nil
            if current.paused {
                hits = []
                finished = current.text.isEmpty ? nil : current
                await index.releaseMemory()
                return
            }
            if current.text.isEmpty {
                hits = []
                finished = nil
                selection.formIntersection(library.items.map(\.id))
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(180))
                guard current == request else { return }
                var changes: RecordingSearchIndex.Changes?
                if let since = finished?.revision, let folders = library.documentChanges(since: since) {
                    changes = .init(since: since, folders: folders)
                }
                let matches = try await index.search(current.text, in: library.items, revision: current.revision,
                                                     changes: changes)
                try Task.checkCancellation()
                guard current == request else { return }
                hits = matches
                selection.formIntersection(matches.map(\.recording.id))
            } catch {
                guard !Task.isCancelled, current == request else { return }
                hits = []
                selection = []
                searchError = error.localizedDescription
            }
            finished = current
        }
    }

    private func row(_ item: SavedRecording, source: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: item.title).font(.headline).lineLimit(2)
                Spacer(minLength: 0)
                favoriteButton(item)
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .foregroundStyle(item.favorite ? Color.orange : Color.secondary)
            }
            if !source.isEmpty {
                Text(source).font(.caption).foregroundStyle(.secondary)
            }
            if let job = overview.folders[item.folder]?.transcript, let queue {
                RecordingJobLabel(job: job, queue: queue)
            } else if item.transcriptOutdated {
                Label("다시 전사 필요", systemImage: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
            } else if library.transcriptByFolder[item.folder] != nil {
                Label("전사 완료", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
            }
            if let job = overview.folders[item.folder]?.minutes, let queue {
                RecordingJobLabel(job: job, queue: queue)
            }
            HStack(spacing: 6) {
                Text(item.createdAt.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "ko_KR"))))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if let transcript = library.transcriptByFolder[item.folder] {
                    documentButton(transcript, icon: "text.alignleft", title: "전사 열기", for: item)
                }
                if library.minutesFolders.contains(item.folder) {
                    documentButton(item.folder.appendingPathComponent(MeetingDocuments.minutesName),
                                   icon: "doc.text", title: "회의록 열기", for: item)
                }
                documentButton(item.folder, icon: "folder", title: "녹음 폴더 열기", for: item)
            }
        }
        .padding(.vertical, 6).tag(item.id)
    }

    private func favoriteButton(_ item: SavedRecording) -> some View {
        let title = item.favorite ? "즐겨찾기 해제" : "즐겨찾기 추가 · 상단 고정"
        return Button(title, systemImage: item.favorite ? "star.fill" : "star") {
            library.setFavorite(item, enabled: !item.favorite)
        }
        .disabled(library.isBusy || library.isLoading || overview.folders[item.folder]?.pending == true ||
                  queue?.comparisonFolders.contains(item.folder) == true)
        .help(title).accessibilityLabel("\(item.title) \(title)")
    }

    private func documentButton(_ url: URL, icon: String, title: String, for item: SavedRecording) -> some View {
        Button { NSWorkspace.shared.open(url) } label: { Image(systemName: icon) }
            .buttonStyle(DocumentButtonStyle()).help(title)
            .accessibilityLabel("\(item.title) \(title)")
    }
}
