import SwiftUI

struct RecordingRecoveryView: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var library: RecordingLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var shelf = RecoveryShelf()
    @State private var refresh = UUID()
    @State private var loading = true
    @State private var current: URL?
    @State private var notice: String?
    @State private var saved: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("복구함", systemImage: "arrow.counterclockwise.circle").font(.title2.bold())
                Spacer()
                if loading || current != nil { ProgressView().controlSize(.small) }
                Button("새로 고침", systemImage: "arrow.clockwise") { refresh = UUID() }
                    .disabled(current != nil || loading)
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction).disabled(current != nil)
            }
            Text("중단된 녹음과 Mac에 남은 녹음을 확인합니다. 저장한 파일을 확인한 뒤에만 복구용 원본을 정리합니다.")
                .font(.callout).foregroundStyle(.secondary)
            if !recorder.canChangeStorage && current == nil {
                Text("녹음과 대기 중인 작업을 마치면 복구하거나 다시 저장할 수 있습니다.").foregroundStyle(.orange)
            }
            if let notice {
                HStack {
                    Text(notice).lineLimit(4).textSelection(.enabled)
                    if let saved { Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([saved]) } }
                }
            }
            if !shelf.warnings.isEmpty {
                Text(shelf.warnings.prefix(3).joined(separator: "\n")).font(.caption).foregroundStyle(.red)
            }
            if shelf.entries.isEmpty {
                ContentUnavailableView(loading ? "녹음을 확인하고 있습니다" : "복구 대기 중인 녹음이 없습니다",
                    systemImage: loading ? "waveform" : "tray",
                    description: Text("이전에 사용한 디스크를 연결하면 목록을 다시 확인합니다."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(shelf.entries) { entry in row(entry) }
                    }
                }
            }
        }
        .padding(22).frame(width: 650, height: 480, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .interactiveDismissDisabled(current != nil)
        .task(id: refresh, priority: .utility) {
            loading = true
            let snapshot = await RecoveryShelf.scan(roots: library.storageRoots)
            guard !Task.isCancelled else { return }
            shelf = snapshot
            loading = false
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            if current == nil { refresh = UUID() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            if current == nil { refresh = UUID() }
        }
    }

    private func row(_ entry: RecoveryShelf.Entry) -> some View {
        let pending = entry.recording == nil
        let size = ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)
        let targets = shelf.destinations(for: entry)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: entry.title).font(.headline).lineLimit(1)
                Spacer()
                Text(pending ? "중단된 녹음 · 원본 \(size)" : "Mac 보관 중 · 전체 음성 \(size)").font(.callout)
            }
            Text(verbatim: entry.folder.path).font(.caption).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            if let reason = recorder.recoveryErrors[entry.folder] {
                Text(reason).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if pending, entry.bytes == 0 {
                Text("기록된 음성이 없어 복구할 수 없습니다. 원본 폴더에서 파일을 확인하세요.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let original = entry.retry?.path {
                let connected = targets.contains { $0.path == original }
                Label((connected ? "저장 가능 · " : "연결 확인 필요 · ") + original,
                      systemImage: connected ? "checkmark.circle" : "externaldrive.badge.exclamationmark")
                    .font(.callout).lineLimit(2)
            }
            HStack {
                Button("원본 폴더 보기") { NSWorkspace.shared.open(entry.folder) }
                Spacer()
                if current == entry.id {
                    Text(pending ? "녹음 복구 중…" : "다시 저장 중…")
                } else if pending && entry.bytes > 0 {
                    Button("다른 위치로 복구…") { chooseLocation(entry) }
                    Button("복구 재시도") { run(entry, to: nil) }.buttonStyle(.borderedProminent)
                } else if !pending {
                    Menu("다시 저장…") {
                        ForEach(targets, id: \.self) { target in
                            Button((target.path == entry.retry?.path ? "원래 위치 · " : "") + target.path) {
                                confirm(entry, to: target)
                            }
                        }
                    }.fixedSize().disabled(targets.isEmpty)
                    if targets.isEmpty { Text("설정에서 저장 위치를 확인하세요.").font(.caption) }
                }
            }.disabled(current != nil || loading || !recorder.canChangeStorage || library.isLoading)
        }.padding(14).card()
    }

    private func chooseLocation(_ entry: RecoveryShelf.Entry) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "여기에 복구"
        panel.message = "선택한 위치에 새 폴더를 만들어 복구합니다. 원래 위치에 남아 있는 M4A 파일은 유지합니다."
        if panel.runModal() == .OK, let url = panel.url { run(entry, to: url) }
    }

    private func confirm(_ entry: RecoveryShelf.Entry, to target: URL) {
        let alert = NSAlert()
        alert.messageText = "‘\(entry.title)’ 녹음을 다시 저장할까요?"
        alert.informativeText = "음성, 전사, 회의록, 메모를 함께 옮깁니다. 저장을 확인한 뒤 Mac에 남은 임시 녹음을 정리합니다.\n\n\(target.path)"
        alert.addButton(withTitle: "다시 저장")
        alert.addButton(withTitle: "취소")
        if alert.runModal() == .alertFirstButtonReturn { run(entry, to: target) }
    }

    private func run(_ entry: RecoveryShelf.Entry, to target: URL?) {
        guard current == nil else { return }
        current = entry.id
        saved = nil
        notice = nil
        Task {
            do {
                let url = try await recorder.recover(entry, from: shelf, to: target)
                saved = url
                notice = "저장 완료 · \(url.path)"
            } catch { notice = error.localizedDescription }
            current = nil
            refresh = UUID()
        }
    }
}
