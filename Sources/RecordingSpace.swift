import SwiftUI

/// 원본 파일을 열지 않고 파일 크기와 식별자만 조회한다.
struct RecordingSpace {
    struct File: Equatable, Sendable {
        let url: URL
        let bytes: Int64
        let number: UInt64
        let modified: Date

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attributes[.size] as? Int64, let number = attributes[.systemFileNumber] as? UInt64,
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            self.url = url
            self.bytes = bytes
            self.number = number
            self.modified = modified
        }
    }

    struct Entry: Identifiable, Sendable {
        let id: URL
        let title: String
        let bytes: Int64
        let date: Date
        let recording: SavedRecording?
        let removable: File?

        static func backup(manifest: URL) -> Self? {
            guard manifest.lastPathComponent.hasSuffix(".backup.json"),
                  let data = try? RecordingInfo.readMetadata(manifest),
                  let info = try? JSONDecoder().decode(RecordingBackups.Entry.self, from: data),
                  info.version == 1, manifest.lastPathComponent == info.id.uuidString + ".backup.json",
                  let archive = File(manifest.deletingLastPathComponent().appendingPathComponent(info.archiveName))
            else { return nil }
            return Entry(id: manifest, title: info.originalFolder, bytes: archive.bytes, date: info.createdAt,
                         recording: nil, removable: archive)
        }

        func check(in roots: Set<URL>) throws -> URL {
            let parent = id.deletingLastPathComponent()
            let root = recording == nil ? parent.deletingLastPathComponent() : parent
            guard roots.contains(where: { $0.path == root.path }),
                  id.resolvingSymlinksInPath().standardizedFileURL.path == id.path else {
                throw RecordingError.invalid("‘\(title)’의 저장 위치가 변경됐습니다. 저장 공간을 다시 확인하세요.")
            }
            guard let removable, File(removable.url) == removable else {
                throw RecordingError.invalid("‘\(title)’ 파일이 변경됐습니다. 저장 공간을 다시 확인하세요.")
            }
            if let recording {
                guard recording.folder == id, recording.audio != removable.url,
                      removable.url == id.appendingPathComponent(RecordingStore.compactAudioName),
                      let original = File(recording.audio), original.number != removable.number,
                      !RecordingRecovery.isPending(in: id),
                      try RecordingStore.recording(in: id) == recording else {
                    throw RecordingError.invalid("원본을 확인할 수 없어 ‘\(title)’의 축소본을 유지합니다.")
                }
            } else {
                guard parent.lastPathComponent == "백업", let saved = Entry.backup(manifest: id),
                      saved.removable == removable, saved.title == title, saved.date == date else {
                    throw RecordingError.invalid("백업 명세가 변경됐습니다. 저장 공간을 다시 확인하세요.")
                }
            }
            return removable.url
        }
    }

    var recordings: [Entry] = []
    var backups: [Entry] = []
    var unavailable = 0
    var total: Int64 { recordings.reduce(0) { $0 + $1.bytes } + backups.reduce(0) { $0 + $1.bytes } }

    static func scan(_ items: [SavedRecording], roots: Set<URL>) async throws -> Self {
        var result = Self()
        let manager = FileManager.default
        for item in items {
            try Task.checkCancellation()
            let folder = item.folder
            guard folder.resolvingSymlinksInPath().standardizedFileURL.path == folder.path,
                  roots.contains(folder.deletingLastPathComponent()),
                  let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]) else {
                result.unavailable += 1
                continue
            }
            var bytes: Int64 = 0
            for file in files {
                if let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                   values.isRegularFile == true, values.isSymbolicLink != true {
                    bytes += Int64(values.fileSize ?? 0)
                }
            }
            let compact = folder.appendingPathComponent(RecordingStore.compactAudioName)
            var removable: File?
            if let candidate = File(compact), let original = File(item.audio),
               original.number != candidate.number, !RecordingRecovery.isPending(in: folder) {
                removable = candidate
            }
            result.recordings.append(Entry(id: folder, title: item.title, bytes: bytes, date: item.createdAt,
                                           recording: item, removable: removable))
        }
        for root in roots {
            let folder = root.appendingPathComponent("백업", isDirectory: true)
            guard manager.fileExists(atPath: folder.path) else { continue }
            guard folder.resolvingSymlinksInPath().standardizedFileURL.path == folder.path,
                  let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
                result.unavailable += 1
                continue
            }
            for file in files where file.lastPathComponent.hasSuffix(".backup.json") {
                try Task.checkCancellation()
                // 디렉터리 열거 결과에 /private 별칭이 붙어도 등록한 폴더 경로로 다시 검증한다.
                let manifest = folder.appendingPathComponent(file.lastPathComponent)
                if let backup = autoreleasepool(invoking: { Entry.backup(manifest: manifest) }) {
                    result.backups.append(backup)
                }
            }
        }
        result.recordings.sort { $0.bytes > $1.bytes }
        result.backups.sort { $0.bytes > $1.bytes }
        return result
    }

    static func clean(_ entries: [Entry], roots: Set<URL>,
                      move: @Sendable (URL) throws -> Void = {
                          try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
                      }) async throws {
        for entry in entries { _ = try entry.check(in: roots) }
        for entry in entries {
            try Task.checkCancellation()
            // ZIP 명세는 보관 기한까지 남겨 휴지통에서 복원한 백업도 인식한다.
            try move(entry.check(in: roots))
        }
    }
}

struct RecordingSpaceView: View {
    @ObservedObject var library: RecordingLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var report = RecordingSpace()
    @State private var selected = Set<URL>()
    @State var backups = false
    @State private var loading = true
    @State private var confirming = false
    @State private var restoration: RecordingSpace.Entry?
    @State private var restoreTask: Task<Void, Never>?
    @State private var notice: String?
    @State private var refresh = UUID()

    private var rows: [RecordingSpace.Entry] { backups ? report.backups : report.recordings }
    private var targets: [RecordingSpace.Entry] { rows.filter { selected.contains($0.id) } }
    private var free: Int64 { targets.reduce(0) { $0 + ($1.removable?.bytes ?? 0) } }
    private func size(_ bytes: Int64) -> String {
        bytes == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func dateLabel(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "ko_KR")))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("저장 공간").font(.title2.bold())
                Text(size(report.total)).foregroundStyle(.secondary)
                Spacer()
                Button("다시 계산", systemImage: "arrow.clockwise") { refresh = UUID() }.disabled(loading || library.isBusy)
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction).disabled(library.isBusy)
            }
            Picker("파일", selection: $backups) {
                Text("녹음 \(report.recordings.count)개").tag(false)
                Text("편집 전 ZIP 백업 \(report.backups.count)개").tag(true)
            }.pickerStyle(.segmented).labelsHidden().onChange(of: backups) { selected = [] }
            Text(backups ? "복원하면 편집 전 녹음이 새 폴더에 추가됩니다. 현재 녹음과 백업 ZIP은 그대로 남습니다." :
                 "녹음별 파일 크기를 합산했습니다. 선택한 공유용 축소본만 정리하고 원본과 문서는 유지합니다.")
                .font(.callout).foregroundStyle(.secondary)
            if report.unavailable > 0 { Text("읽을 수 없는 폴더 \(report.unavailable)개를 제외했습니다.").foregroundStyle(.orange) }
            List(rows) { entry in
                HStack(spacing: 12) {
                    Toggle("정리 선택", isOn: Binding(get: { selected.contains(entry.id) }, set: { on in
                        if on { selected.insert(entry.id) } else { selected.remove(entry.id) }
                    })).toggleStyle(.checkbox).labelsHidden().disabled(entry.removable == nil)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title).lineLimit(1).fontWeight(.medium)
                        Text(dateLabel(entry.date))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !backups, let compact = entry.removable {
                        Text("축소본 \(size(compact.bytes))").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(size(entry.bytes)).monospacedDigit()
                    if backups {
                        Button("복원…") { restoration = entry }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(!library.canRestoreBackup || restoreTask != nil)
                            .help("편집 전 원본을 별도 녹음으로 복원")
                    }
                    Button("Finder에서 보기", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([entry.recording?.folder ?? entry.removable?.url ?? entry.id])
                    }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }.padding(.vertical, 4)
            }
            .overlay {
                if loading { ProgressView() }
                else if rows.isEmpty { Text("표시할 파일이 없습니다.").foregroundStyle(.secondary) }
            }
            .disabled(loading || library.isBusy)
            if let restoreTask {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("백업 파일을 확인하고 원본을 복원하고 있습니다…").font(.callout)
                    Spacer()
                    Button("복원 취소") { restoreTask.cancel() }
                }
            } else if let notice {
                Text(notice).font(.callout).textSelection(.enabled)
            }
            HStack {
                Text("선택 \(selected.count)개 · \(size(free))").monospacedDigit()
                Spacer()
                Button("휴지통으로 이동…", systemImage: "trash", role: .destructive) { confirming = true }
                    .disabled(loading || selected.isEmpty || library.isBusy)
            }
        }.padding(24).frame(width: 630, height: 500)
        .background(Color(nsColor: .windowBackgroundColor))
        .interactiveDismissDisabled(library.isBusy || restoreTask != nil)
        .onChange(of: library.underMemoryPressure) { _, limited in
            if limited { restoreTask?.cancel() }
        }
        .task(id: refresh, priority: .utility) {
            loading = true
            selected = []
            do {
                let current = try await RecordingSpace.scan(library.items, roots: library.storageRoots)
                try Task.checkCancellation()
                report = current
                loading = false
            } catch { if !Task.isCancelled { notice = error.localizedDescription; loading = false } }
        }
        .alert("편집 전 원본을 복원할까요?", isPresented: Binding(
            get: { restoration != nil }, set: { if !$0 { restoration = nil } }
        ), presenting: restoration) { entry in
            Button("새 녹음으로 복원") {
                restoreTask = Task(priority: .utility) {
                    defer { restoreTask = nil; refresh = UUID() }
                    do {
                        let restored = try await library.restoreBackup(entry)
                        notice = "‘\(restored.title)’을 녹음 목록에 추가했습니다."
                    } catch is CancellationError {
                        notice = library.underMemoryPressure
                            ? "메모리 여유가 부족해 복원을 중단했습니다. 백업은 보관했습니다."
                            : "복원을 취소했습니다. 백업은 보관했습니다."
                    } catch { notice = error.localizedDescription }
                }
            }
            Button("취소", role: .cancel) {}
        } message: { entry in
            Text("‘\(entry.title)’의 \(dateLabel(entry.date)) 백업을 같은 저장 위치에 복원합니다. 현재 녹음과 백업 ZIP을 유지합니다.")
        }
        .confirmationDialog("\(backups ? "편집 전 ZIP 백업" : "공유용 축소본") \(targets.count)개를 휴지통으로 옮길까요?",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button("휴지통으로 이동", role: .destructive) {
                let files = targets
                Task {
                    do {
                        try await library.cleanStorage(files)
                        notice = "\(files.count)개를 휴지통으로 옮겼습니다."
                    } catch { notice = error.localizedDescription }
                    refresh = UUID()
                }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text(backups ? "이 백업에는 편집하기 전 원본이 있습니다. 휴지통을 비우면 복원할 수 없습니다." :
                 "선택한 축소본만 이동합니다. 필요할 때 다시 만들 수 있습니다.")
        }
    }
}
