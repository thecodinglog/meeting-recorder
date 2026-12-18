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

    /// 하나면 녹음 폴더 안을 열고, 여러 개면 상위 폴더에서 고른 폴더들을 선택한 채 보여 준다.
    private func openFolders(_ ids: Set<URL>) {
        let folders = library.items.filter { ids.contains($0.id) }.map(\.folder)
        if folders.count == 1, let folder = folders.first {
            NSWorkspace.shared.open(folder)
        } else if !folders.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(folders)
        }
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
                TextField("이름·날짜·전사·회의록", text: $query).textFieldStyle(.plain)
                    .accessibilityLabel("녹음 이름·날짜·전사·회의록 검색")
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
                Button("폴더 열기") { openFolders(selection) }
                    .help("녹음 하나를 고르면 그 폴더를, 여러 개를 고르면 상위 폴더에서 선택해 보여 줍니다.")
                    .disabled(selection.isEmpty)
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
        let jobs = overview.folders[item.folder]
        return RecordingRow(
            item: item, source: source,
            transcript: library.transcriptByFolder[item.folder],
            hasMinutes: library.minutesFolders.contains(item.folder),
            transcriptJob: jobs?.transcript.flatMap { $0.status == .completed ? nil : $0 },
            minutesJob: jobs?.minutes.flatMap { $0.status == .completed ? nil : $0 },
            queue: queue
        ) { favoriteButton(item) }
        .tag(item.id)
    }

    private func favoriteButton(_ item: SavedRecording) -> some View {
        let title = item.favorite ? "고정 해제" : "상단 고정"
        return Button(title, systemImage: item.favorite ? "pin.fill" : "pin") {
            library.setFavorite(item, enabled: !item.favorite)
        }
        .disabled(library.isBusy || library.isLoading || overview.folders[item.folder]?.pending == true)
        .help(title).accessibilityLabel("\(item.title) \(title)")
    }
}

/// 목록 한 줄. 자주 보는 정보만 남기고 고정 버튼은 마우스를 올렸을 때 보인다.
private struct RecordingRow<Pin: View>: View {
    let item: SavedRecording
    let source: String
    let transcript: URL?
    let hasMinutes: Bool
    let transcriptJob: RecordingQueueOverview.Job?
    let minutesJob: RecordingQueueOverview.Job?
    let queue: TranscriptionQueue?
    @ViewBuilder let pin: () -> Pin
    @State private var hovered = false

    /// 아이콘이 없는 칸. 아이콘 버튼과 같은 크기로 자리만 잡는다.
    private var emptySlot: some View {
        Color.clear.frame(width: RowIconSlot.width, height: RowIconSlot.height).accessibilityHidden(true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: item.title)
                    .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                // 호버 여부와 상관없이 자리를 잡아 두고 보이기만 바꾼다. 조건부로 넣으면 행 크기가 바뀌어 목록이 흔들린다.
                // 회의록 버튼과 같은 스타일·크기라 맨 오른쪽 열에 맞고, 마우스를 올리면 버튼 배경이 깔린다.
                pin()
                    .labelStyle(.iconOnly)
                    .buttonStyle(RowIconButtonStyle(tint: item.favorite ? .orange : nil))
                    .opacity(item.favorite || hovered ? 1 : 0)
                    .allowsHitTesting(item.favorite || hovered)
            }
            HStack(spacing: 6) {
                Text(Self.date(item.createdAt))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                // 전사·회의록 순서의 고정 열. 없는 항목도 빈 칸으로 남겨 아이콘이 줄마다 같은 위치에 선다.
                if let transcript {
                    icon("text.alignleft", title: "전사 열기") { NSWorkspace.shared.open(transcript) }
                } else {
                    emptySlot
                }
                if hasMinutes {
                    icon("doc.text", title: "회의록 열기") {
                        NSWorkspace.shared.open(item.folder.appendingPathComponent(MeetingDocuments.minutesName))
                    }
                } else {
                    emptySlot
                }
            }
            if !source.isEmpty {
                Text(source).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let transcriptJob, let queue {
                RecordingJobLabel(job: transcriptJob, queue: queue)
            } else if item.transcriptOutdated {
                Label("다시 전사 필요", systemImage: "arrow.clockwise").font(.caption).foregroundStyle(.secondary)
            }
            if let minutesJob, let queue {
                RecordingJobLabel(job: minutesJob, queue: queue)
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }

    private func icon(_ name: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name) }
            .buttonStyle(RowIconButtonStyle())
            .help(title)
            .accessibilityLabel("\(item.title) \(title)")
    }

    /// 오늘·어제는 시각만, 올해는 월·일과 시각, 그 전은 날짜만 보여 준다.
    static func date(_ date: Date, now: Date = .now, calendar: Calendar = .current) -> String {
        let locale = Locale(identifier: "ko_KR")
        let time = date.formatted(.dateTime.hour().minute().locale(locale))
        if calendar.isDate(date, inSameDayAs: now) { return "오늘 \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "어제 \(time)"
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return "\(date.formatted(.dateTime.month().day().locale(locale))) \(time)"
        }
        return date.formatted(.dateTime.year().month().day().locale(locale))
    }
}

/// 목록 줄 오른쪽 아이콘 한 칸의 크기. 빈 칸도 같은 크기로 자리를 잡아 줄마다 아이콘 열이 맞는다.
private enum RowIconSlot {
    static let width: CGFloat = 22
    static let height: CGFloat = 20
}

/// 테두리 없이 아이콘만 두고 마우스를 올리면 옅은 배경을 깐다.
/// tint를 주면 호버와 상관없이 그 색으로 그린다(고정된 핀).
private struct RowIconButtonStyle: ButtonStyle {
    var tint: Color?

    func makeBody(configuration: Configuration) -> some View { HoverIcon(configuration: configuration, tint: tint) }

    private struct HoverIcon: View {
        let configuration: ButtonStyle.Configuration
        let tint: Color?
        @State private var hovered = false
        var body: some View {
            configuration.label
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint ?? (hovered ? Color.primary : Color.secondary))
                .frame(width: RowIconSlot.width, height: RowIconSlot.height)
                .background(RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.18 : hovered ? 0.1 : 0)))
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}
