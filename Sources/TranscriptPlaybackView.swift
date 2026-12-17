import AppKit
import SwiftUI
import Combine

/// 다른 녹음의 작업이 끝나도 현재 문서의 검색 결과와 진행 중인 발화 분석을 유지한다.
struct TranscriptPlaybackInput: Equatable {
    let revision: UUID
    let folder: URL
    let editID: UUID?
    let offset: Double
    let duration: Double
    let minutes: URL?

    func needsReload(from previous: Self, changedFolders: Set<URL>?) -> Bool {
        folder != previous.folder || editID != previous.editID || offset != previous.offset ||
        duration != previous.duration || minutes != previous.minutes ||
        (revision != previous.revision && changedFolders?.contains(folder) != false)
    }
}

struct TranscriptPlaybackView: View {
    @ObservedObject var library: RecordingLibrary
    @ObservedObject var notes: MeetingNotesModel
    let recording: SavedRecording
    let libraryQuery: String

    var body: some View {
        if notes.folder == recording.folder, !recording.transcriptOutdated,
           notes.document != nil || notes.minutesURL != nil {
            TranscriptReader(library: library, notes: notes, recording: recording, libraryQuery: libraryQuery)
                .id(recording.id)
        }
    }
}

private struct TranscriptReader: View {
    @ObservedObject var library: RecordingLibrary
    @ObservedObject var notes: MeetingNotesModel
    let recording: SavedRecording
    let libraryQuery: String
    @State private var expanded = false
    @State private var showMinutes = false
    @State private var query = ""
    @State private var speaker = ""
    @State private var index: TranscriptPlayback?
    @State private var results: [TranscriptPlayback.Cue] = []
    @State private var loading = false
    @State private var error: String?
    @State private var editor: TranscriptEditTarget?
    @State private var original: URL?
    @State private var loadGeneration = UUID()

    private var minutes: URL? { showMinutes || notes.document == nil ? notes.minutesURL : nil }
    private var names: [String: String] {
        Dictionary(notes.profiles.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
    }
    private var input: TranscriptPlaybackInput {
        TranscriptPlaybackInput(revision: library.documentRevision, folder: recording.folder,
                                editID: recording.editID, offset: recording.mainOffset,
                                duration: library.duration, minutes: minutes)
    }
    private struct Filter: Equatable {
        let index: UUID?
        let query: String
        let speaker: String
        let names: [String: String]
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded && library.underMemoryPressure {
                Text("메모리 여유가 생기면 발화 검색을 다시 시작합니다.").font(.callout).foregroundStyle(.secondary)
            } else if expanded {
                contents
                    .onChange(of: input) { previous, current in
                        let changes = library.documentChanges(since: previous.revision)
                        if current.needsReload(from: previous, changedFolders: changes) {
                            loadGeneration = UUID()
                        }
                    }
                    .task(id: loadGeneration, priority: .utility) {
                        await load()
                    }
                    .task(id: Filter(index: index?.id, query: query, speaker: speaker, names: names), priority: .utility) {
                        await search()
                    }
                    .padding(.top, 10)
            }
        } label: {
            Label("전사·회의록에서 바로 듣기", systemImage: "text.magnifyingglass").font(.headline)
        }
        .padding(16).card()
        .sheet(item: $editor) { target in
            TranscriptEditView(library: library, notes: notes, recording: recording, target: target)
        }
        .onChange(of: libraryQuery, initial: true) { _, value in
            query = value
            if !value.isEmpty { expanded = true }
        }
        .onChange(of: expanded) { _, visible in
            if !visible { index = nil; results = [] }
        }
        .onChange(of: library.underMemoryPressure) { _, limited in
            if limited { index = nil; results = []; loading = false }
        }
    }

    @ViewBuilder private var contents: some View {
        let displayNames = names
        VStack(alignment: .leading, spacing: 10) {
            if notes.document != nil, notes.minutesURL != nil {
                Picker("문서", selection: $showMinutes) {
                    Text("전사").tag(false)
                    Text("회의록 근거 시각").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 290)
            }
            HStack {
                TextField(minutes == nil ? "발화 검색" : "회의록 근거 문장 검색", text: $query)
                    .textFieldStyle(.roundedBorder)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("검색 지우기")
                }
                if minutes == nil, let index, !index.speakers.isEmpty {
                    Picker("화자", selection: $speaker) {
                        Text("모든 화자").tag("")
                        ForEach(index.speakers, id: \.self) { id in Text(displayNames[id] ?? id).tag(id) }
                    }.labelsHidden().frame(maxWidth: 145)
                }
            }
            if minutes == nil, let document = notes.document {
                HStack {
                    Button("교정 사전…", systemImage: "character.book.closed") {
                        editor = TranscriptEditTarget(document: document, index: nil)
                    }
                    .disabled(library.isBusy || !library.canModify(recording))
                    if let original {
                        Button("전사 원본 열기") { NSWorkspace.shared.open(original) }
                    }
                }
            }
            if loading {
                ProgressView().controlSize(.small)
            } else if let error {
                Text(error).font(.callout).foregroundStyle(.secondary)
            } else if results.isEmpty {
                Text(minutes != nil && index?.cues.isEmpty == true ? "회의록에 재생할 근거 시각이 없습니다." : "일치하는 문장이 없습니다.")
                    .font(.callout).foregroundStyle(.secondary)
                if minutes == nil, notes.minutesURL != nil {
                    Button("회의록 근거 시각에서 찾기") { showMinutes = true }
                }
            } else {
                Text("\(results.count)건")
                    .font(.caption).foregroundStyle(.secondary)
                CueList(cues: results, names: displayNames, clock: library.clock, playing: library.isPlaying,
                        edit: minutes == nil && library.canModify(recording) ? edit : nil,
                        toggle: { library.togglePlayback() }) { cue in
                    library.pause()
                    library.seek(to: cue.playFrom)
                    library.togglePlayback()
                }
                .disabled(library.isBusy || library.isLoading || library.duration <= 0)
            }
        }
    }

    private func edit(_ cue: TranscriptPlayback.Cue) {
        guard let document = notes.document, document.segments.indices.contains(cue.id),
              document.segments[cue.id].text == cue.text else { return }
        editor = TranscriptEditTarget(document: document, index: cue.id)
    }

    private func load() async {
        index = nil
        results = []
        loading = true
        error = nil
        let originalURL = recording.folder.appendingPathComponent(MeetingDocuments.originalTextName)
        original = FileManager.default.fileExists(atPath: originalURL.path) ? originalURL : nil
        do {
            let loaded = try await TranscriptPlayback.load(segments: notes.document?.segments ?? [],
                minutesURL: minutes, offset: recording.mainOffset, duration: library.duration)
            try Task.checkCancellation()
            if !speaker.isEmpty, !loaded.speakers.contains(speaker) { speaker = "" }
            index = loaded
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
            loading = false
        }
    }

    private func search() async {
        guard let index else { return }
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
            let matches = try await index.filtered(query: query, speaker: speaker, names: names)
            try Task.checkCancellation()
            guard index.id == self.index?.id else { return }
            results = matches
            loading = false
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
            loading = false
        }
    }
}

private struct CueList: View {
    let cues: [TranscriptPlayback.Cue]
    let names: [String: String]
    let clock: PlaybackClock
    let playing: Bool
    let edit: ((TranscriptPlayback.Cue) -> Void)?
    let toggle: () -> Void
    let play: (TranscriptPlayback.Cue) -> Void
    @State private var active: Int?
    @State private var follow = true
    @AppStorage("transcriptList.height") private var height = 230.0
    @State private var resizeBase: Double?

    var body: some View {
        ScrollViewReader { proxy in
            List(cues) { cue in
                HStack(alignment: .top) {
                    row(cue)
                    if let edit {
                        Button { edit(cue) } label: { Image(systemName: "pencil") }
                            .buttonStyle(DocumentButtonStyle())
                            .help("발화 내용과 화자 수정 · 단어 선택 후 사전 등록")
                            .accessibilityLabel("발화 내용과 화자 수정")
                    }
                }
            }
            .listStyle(.plain)
            .frame(height: min(max(height, 140), 900))
            .onReceive(clock.$position.map { TranscriptPlayback.current(in: cues, at: $0) }.removeDuplicates()) { current in
                if active != current { active = current }
            }
            .onChange(of: active) { _, current in
                if follow, let current { proxy.scrollTo(current, anchor: .center) }
            }
            resizeGrip
            Toggle("현재 발화 따라가기", isOn: $follow).font(.caption)
        }
    }

    /// 목록 아래 손잡이를 끌어 높이를 바꾼다. 마지막 높이는 다음에도 유지한다.
    private var resizeGrip: some View {
        Capsule().fill(Color.secondary.opacity(0.45)).frame(width: 40, height: 5)
            .frame(maxWidth: .infinity).frame(height: 12)
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                if resizeBase == nil { resizeBase = min(max(height, 140), 900) }
                height = min(max((resizeBase ?? height) + value.translation.height, 140), 900)
            }.onEnded { _ in resizeBase = nil })
            .help("끌어서 목록 높이 조절")
            .accessibilityLabel("발화 목록 높이")
            .accessibilityAdjustableAction { direction in
                height = min(max(height + (direction == .increment ? 40 : -40), 140), 900)
            }
    }

    /// 타임코드 아래 작은 버튼은 지금 발화면 재생과 일시정지를 오가고, 다른 발화면 그 발화부터 재생한다.
    private func row(_ cue: TranscriptPlayback.Cue) -> some View {
        let current = active == cue.id
        let pausing = current && playing
        return HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 4) {
                Text(RecordingLibrary.time(cue.start))
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(Theme.blue)
                Button { current ? toggle() : play(cue) } label: {
                    Image(systemName: pausing ? "pause.fill" : "play.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(current ? Color.white : Theme.blue)
                        .frame(width: 22, height: 18)
                        .background(Capsule().fill(current ? Theme.blue : Theme.blue.opacity(0.12)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(pausing ? "일시 정지" : "재생")
                .accessibilityLabel("\(RecordingLibrary.time(cue.start)) \(pausing ? "일시 정지" : "재생")")
            }
            Button { play(cue) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    if !cue.speaker.isEmpty {
                        Text(names[cue.speaker] ?? cue.speaker).font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    Text(cue.text).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        .padding(6)
        .background(current ? Theme.blue.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
    }
}
