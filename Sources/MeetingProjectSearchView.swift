import AppKit
import SwiftUI

struct MeetingProjectSearchView<TaskRow: View>: View {
    let entries: [MeetingManagementEntry]
    let project: String?
    let revision: UUID
    let transcripts: [URL: URL]
    let minutes: Set<URL>
    let open: (SavedRecording, Double?) -> Void
    let taskRow: (MeetingTask, MeetingManagementEntry) -> TaskRow

    @State private var query = ""
    @State private var scope = MeetingProjectSearch.Scope.all
    @State private var request: UUID?
    @State private var results: MeetingProjectSearch?
    @State private var changed = false
    @FocusState private var focused: Bool

    private var phrase: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var tooLong: Bool { phrase.utf8.count > MeetingProjectSearch.queryByteLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("녹음 제목, 메모·태그, 결정 사항, 할 일, 회의록, 전사에서 찾기", text: $query)
                    .focused($focused).textFieldStyle(.roundedBorder)
                    .onSubmit { search() }
                Picker("검색 범위", selection: $scope) {
                    ForEach(MeetingProjectSearch.Scope.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }.labelsHidden().frame(width: 114)
                if request != nil {
                    Button("중지") { clear() }
                } else {
                    Button("검색", systemImage: "magnifyingglass") { search() }
                        .disabled(phrase.isEmpty || tooLong)
                }
            }
            if let results {
                if results.skippedFiles > 0 {
                    Text("읽지 못한 문서 \(results.skippedFiles)개를 건너뛰었습니다.")
                        .foregroundStyle(.orange).font(.caption)
                }
                if results.hits.isEmpty {
                    ContentUnavailableView("일치하는 녹음이 없습니다", systemImage: "magnifyingglass",
                                           description: Text("프로젝트나 검색 범위를 바꿔 보세요."))
                } else {
                    List(results.hits) { hit in
                        if entries.indices.contains(hit.row), entries[hit.row].id == hit.id {
                            row(hit, entry: entries[hit.row])
                        }
                    }
                    Text("녹음 \(results.hits.count)개 · 녹음마다 한 곳씩 최근 \(MeetingProjectSearch.resultLimit)개까지 표시합니다. 특정 문서를 찾으려면 검색 범위를 바꾸세요.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if request != nil {
                ProgressView("선택한 프로젝트의 문서를 찾고 있습니다…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(tooLong ? "검색어를 줄여 주세요" : changed ? "문서가 변경되었습니다" : "프로젝트 통합 검색",
                                       systemImage: "text.magnifyingglass",
                                       description: Text(changed ? "검색을 다시 실행해 최신 결과를 확인하세요." :
                                        "위에서 프로젝트를 선택하고 검색어를 입력한 뒤 Return 키를 누르세요."))
            }
        }
        .onAppear { focused = true }
        .onDisappear { clear() }
        .onChange(of: query) { clear() }
        .onChange(of: project) { clear() }
        .onChange(of: scope) { clear() }
        .onChange(of: revision) {
            if request != nil || results != nil {
                clear()
                changed = true
            }
        }
        .task(id: request, priority: .utility) {
            guard let current = request else { return }
            let found = try? await MeetingProjectSearch.search(phrase, scope: scope, project: project,
                                                                entries: entries, transcripts: transcripts, minutes: minutes)
            guard !Task.isCancelled, request == current else { return }
            results = found
            request = nil
        }
    }

    private func search() {
        guard request == nil, !phrase.isEmpty, !tooLong else { return }
        clear()
        request = UUID()
    }

    private func clear() {
        request = nil
        results = nil
        changed = false
    }

    private func row(_ hit: MeetingProjectSearch.Hit, entry: MeetingManagementEntry) -> some View {
        let excerpt = hit.excerpt
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(entry.recording.title) { open(entry.recording, nil) }
                    .buttonStyle(.link).font(.headline).lineLimit(1)
                Text(entry.recording.createdAt, style: .date).font(.caption).foregroundStyle(.secondary)
                Text(entry.project.isEmpty ? "미분류" : entry.project)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if let file = hit.file {
                    if hit.task == nil, let seconds = excerpt.seconds {
                        Button(RecordingLibrary.time(seconds), systemImage: "play.fill") {
                            open(entry.recording, seconds)
                        }.controlSize(.small).help("해당 시각 3초 전부터 재생")
                    }
                    Button("문서 열기") { NSWorkspace.shared.open(file) }.controlSize(.small)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(hit.source).font(.caption).foregroundStyle(.secondary)
                (Text(excerpt.before) + Text(excerpt.match).bold().foregroundColor(.accentColor) + Text(excerpt.after))
                    .textSelection(.enabled)
            }
            if let task = hit.task { taskRow(task, entry) }
        }.padding(.vertical, 6)
    }
}
