import SwiftUI
import Carbon.HIToolbox

/// 책갈피 시각은 현재 전체 파일의 재생 위치를 기준으로 저장한다.
struct RecordingBookmark: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var time: Double
    var note: String

    init(time: Double, note: String) {
        self.time = max(0, time)
        self.note = String(note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
    }
}

@MainActor
final class RecordingBookmarks: ObservableObject {
    nonisolated static let fileName = ".bookmarks.json"
    @Published var note = ""
    @Published private(set) var message: String?
    @Published private(set) var shortcutAvailable = false
    private var folder: URL?
    private var started: TimeInterval = 0
    private var recordingTime: (() -> TimeInterval?)?
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?

    nonisolated static func read(in folder: URL) throws -> [RecordingBookmark] {
        let file = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let marks = try JSONDecoder().decode([RecordingBookmark].self, from: RecordingInfo.readMetadata(file))
        guard marks.count <= 1_000, marks.allSatisfy({ $0.time.isFinite && $0.time >= 0 && $0.time < 1e9 }),
              Set(marks.map(\.id)).count == marks.count else { throw CocoaError(.fileReadCorruptFile) }
        return marks
    }

    nonisolated static func save(_ marks: [RecordingBookmark], in folder: URL) throws {
        let data = try JSONEncoder().encode(marks)
        guard marks.count <= 1_000, data.count <= 1_024 * 1_024 else {
            throw RecordingError.invalid("책갈피 저장 한도에 도달했습니다. 이전 책갈피를 정리하세요.")
        }
        try data.write(to: folder.appendingPathComponent(fileName), options: .atomic)
    }

    nonisolated static func trim(in folder: URL, start: Double, end: Double) throws {
        let marks = try read(in: folder)
        guard !marks.isEmpty else { return }
        let kept = marks.compactMap { mark -> RecordingBookmark? in
            guard mark.time >= start, mark.time < end else { return nil }
            var shifted = mark
            shifted.time -= start
            return shifted
        }
        try save(kept, in: folder)
    }

    nonisolated static func prompt(in folder: URL) -> String {
        guard let marks = try? read(in: folder), !marks.isEmpty,
              let recording = try? RecordingStore.recording(in: folder),
              recording.mainOffset >= 0, recording.mainOffset < 1e9 else { return "" }
        return marks.prefix(40).map { mark in
            let seconds = Int(mark.time + recording.mainOffset)
            let stamp = String(format: "[%02d:%02d:%02d]", seconds / 3600, seconds / 60 % 60, seconds % 60)
            return stamp + " " + mark.note.prefix(160).replacingOccurrences(of: "\n", with: " ")
        }.joined(separator: "\n")
    }

    func begin(folder: URL, useShortcut: Bool = !LaunchMode.isCheck, recordingTime: (() -> TimeInterval?)? = nil) {
        end()
        self.folder = folder
        self.recordingTime = recordingTime
        started = ProcessInfo.processInfo.systemUptime
        guard useShortcut else { return }
        // 녹음 중 ⌥⌘B 조합만 등록한다. 다른 앱의 키 입력을 감시하지 않는다.
        let target = GetApplicationEventTarget()
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var token = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &token) == noErr,
                  token.signature == 0x4D52424D, token.id == 1 else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                Unmanaged<RecordingBookmarks>.fromOpaque(context).takeUnretainedValue().add()
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return }
        let token = EventHotKeyID(signature: 0x4D52424D, id: 1)
        shortcutAvailable = RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(cmdKey | optionKey),
                                                token, target, 0, &key) == noErr
    }

    func add(elapsed: TimeInterval? = nil) {
        guard let folder else { return }
        let position: TimeInterval
        if let recordingTime {
            guard let value = recordingTime() else { return }
            position = value
        } else { position = elapsed ?? (ProcessInfo.processInfo.systemUptime - started) }
        let mark = RecordingBookmark(time: position - 10, note: note)
        do {
            var marks = try Self.read(in: folder)
            marks.append(mark)
            try Self.save(marks, in: folder)
            note = ""
            message = "\(RecordingLibrary.time(mark.time))에 책갈피를 추가했습니다."
        } catch { message = "책갈피 저장 실패 · \(error.localizedDescription)" }
    }

    func end() {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
        key = nil
        handler = nil
        shortcutAvailable = false
        folder = nil
        recordingTime = nil
        note = ""
        message = nil
    }

    deinit {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
    }
}

struct LiveBookmarkView: View {
    @ObservedObject var bookmarks: RecordingBookmarks

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("메모 (선택)", text: $bookmarks.note)
                    .textFieldStyle(.roundedBorder).onSubmit { bookmarks.add() }
                Button("책갈피", systemImage: "bookmark.fill") { bookmarks.add() }
                    .help("10초 전 위치를 저장합니다.")
            }
            Text(bookmarks.message ?? (bookmarks.shortcutAvailable ? "⌥⌘B로 10초 전 위치에 책갈피 추가" : "버튼을 누르면 10초 전 위치를 저장합니다."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct RecordingBookmarkList: View {
    @ObservedObject var library: RecordingLibrary
    @State private var expanded = false
    @State private var draft = ""
    @State private var editing: RecordingBookmark?

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(spacing: 8) {
                    HStack {
                        TextField("책갈피 메모 (선택)", text: $draft).textFieldStyle(.roundedBorder)
                            .onSubmit { save() }
                        Button(editing == nil ? "현재 위치 추가" : "수정 저장") { save() }
                            .disabled(library.duration <= 0)
                        if editing != nil { Button("취소") { reset() } }
                    }
                    if !library.bookmarks.isEmpty {
                        ScrollView {
                            LazyVStack(spacing: 6) {
                                ForEach(library.bookmarks) { mark in
                                    HStack {
                                        Button {
                                            library.pause()
                                            library.seek(to: mark.time)
                                            library.togglePlayback()
                                        } label: {
                                            Label(RecordingLibrary.time(mark.time), systemImage: "play.fill")
                                                .monospacedDigit().foregroundStyle(Theme.blue)
                                        }.buttonStyle(.plain)
                                        Text(mark.note).lineLimit(1).help(mark.note)
                                        Spacer()
                                        Button("메모 수정", systemImage: "pencil") {
                                            editing = mark
                                            draft = mark.note
                                        }.labelStyle(.iconOnly)
                                        Button("책갈피 삭제", systemImage: "trash", role: .destructive) {
                                            if editing?.id == mark.id { reset() }
                                            library.saveBookmark(mark, removing: true)
                                        }.labelStyle(.iconOnly)
                                    }
                                }
                            }
                        }
                        .frame(height: min(165, CGFloat(library.bookmarks.count) * 32))
                    }
                }.padding(.top, 8)
            }
        } label: {
            Label("책갈피 \(library.bookmarks.count)개", systemImage: "bookmark")
                .font(.headline)
        }
        .padding(14).card()
    }

    private func save() {
        guard library.duration > 0 else { return }
        var mark = RecordingBookmark(time: editing?.time ?? min(library.position, max(0, library.duration - 0.1)), note: draft)
        if let editing { mark.id = editing.id }
        library.saveBookmark(mark)
        reset()
    }

    private func reset() { editing = nil; draft = "" }
}
