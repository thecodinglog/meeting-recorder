import AppKit
import SwiftUI

struct RecordingSidebar: View {
    static let showRecording = Notification.Name("showRecordingInLibrary")

    @ObservedObject var library: RecordingLibrary
    @Binding var selection: Set<URL>
    @Binding var query: String
    @State private var index = RecordingSearchIndex()
    @State private var hits: [RecordingSearchHit] = []
    @State private var finished: SearchRequest?
    @State private var searchError: String?
    @State private var removal: [SavedRecording] = []
    @State private var confirmRemoval = false
    @State private var removalError: String?

    private struct SearchRequest: Equatable {
        let text: String
        let revision: UUID
    }

    private var request: SearchRequest {
        SearchRequest(text: query.trimmingCharacters(in: .whitespacesAndNewlines),
                      revision: library.documentRevision)
    }

    private var visibleRows: [RecordingSearchHit] {
        if !request.text.isEmpty, finished != nil { return hits }
        return library.items.map { RecordingSearchHit(recording: $0, source: "") }
    }

    private var searching: Bool { !request.text.isEmpty && finished != request }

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
                if !ids.isEmpty {
                    Button("휴지통으로 이동", systemImage: "trash", role: .destructive) { requestRemoval(ids) }
                }
            }
            .onDeleteCommand { if !selection.isEmpty { requestRemoval(selection) } }
            .disabled(library.isBusy || searching)
            .overlay {
                if !request.text.isEmpty {
                    if finished != request {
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
        .task(id: request) {
            let current = request
            searchError = nil
            if current.text.isEmpty {
                hits = []
                finished = nil
                selection.formIntersection(library.items.map(\.id))
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let matches = try await index.search(current.text, in: library.items, revision: current.revision)
                try Task.checkCancellation()
                hits = matches
                selection.formIntersection(matches.map(\.recording.id))
            } catch {
                guard !Task.isCancelled else { return }
                hits = []
                selection = []
                searchError = error.localizedDescription
            }
            finished = current
        }
    }

    private func row(_ item: SavedRecording, source: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.title).font(.headline).lineLimit(2)
            if !source.isEmpty {
                Text(source).font(.caption).foregroundStyle(.secondary)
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

    private func documentButton(_ url: URL, icon: String, title: String, for item: SavedRecording) -> some View {
        Button { NSWorkspace.shared.open(url) } label: { Image(systemName: icon) }
            .buttonStyle(DocumentButtonStyle()).help(title)
            .accessibilityLabel("\(item.title) \(title)")
    }
}
