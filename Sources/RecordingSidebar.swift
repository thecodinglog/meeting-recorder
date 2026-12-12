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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("이름·날짜·전사·회의록 검색", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("검색 지우기")
                }
            }.padding(10)
            Divider()
            List(visibleRows, id: \.recording.id, selection: $selection) { hit in
                row(hit.recording, source: hit.source)
            }
            .disabled(library.isBusy || (!request.text.isEmpty && finished != request))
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
                Spacer()
                Button("백업 폴더") { library.openBackups() }
            }.padding(12)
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
