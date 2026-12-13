import Darwin
import Foundation

enum RecordingBackupRestore {
    private typealias Identity = RecordingDestination.Identity
    private static let reserve: Int64 = 64 * 1_024 * 1_024

    /// 백업 ZIP과 편집본을 모두 남긴다. 검사가 끝난 임시 폴더만 새 이름으로 공개한다.
    static func restore(_ entry: RecordingSpace.Entry, roots: Set<URL>,
                        capacity: @Sendable (URL) -> Int64? = { RecordingDestination.capacity($0) }) async throws -> SavedRecording {
        try Task.checkCancellation()
        guard entry.recording == nil, let archive = entry.removable else {
            throw RecordingError.invalid("편집 전 ZIP 백업을 선택하세요.")
        }
        let zip = try entry.check(in: roots)
        let root = zip.deletingLastPathComponent().deletingLastPathComponent()
        let identity = try Identity(root)
        guard let available = capacity(root), available > reserve else {
            throw RecordingError.invalid("복원할 저장 위치의 여유 공간과 연결 상태를 확인하세요.")
        }
        let id = UUID().uuidString
        let original = entry.title.precomposedStringWithCanonicalMapping
        let prefix = original.utf8.count <= 150 ? original : "회의"
        let title = try RecordingStore.validTitle("\(prefix)-복원-\(id.prefix(8))")
        let destination = root.appendingPathComponent(title, isDirectory: true)
        let stage = root.appendingPathComponent(".restore-\(id)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stageID = try Identity(stage)
        defer {
            if (try? Identity(stage)) == stageID { try? fm.removeItem(at: stage) }
        }
        let worker = Task.detached(priority: .utility) {
            try archive.readChecked { input in
                let zip = RecordingBackupZIP(input: input, size: UInt64(archive.bytes), folder: entry.title)
                try zip.extract(to: stage, capacity: UInt64(available - reserve))
            }
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        guard try Identity(stage) == stageID else { throw RecoveryShelf.changed }
        let audio = try RecordingStore.recording(in: stage)
        let name = audio.audio.lastPathComponent
        guard audio.folder.path == stage.path, audio.audio.pathExtension.lowercased() == "m4a",
              !name.hasPrefix("."), name.caseInsensitiveCompare(RecordingStore.compactAudioName) != .orderedSame,
              let file = RecordingSpace.File(audio.audio), file.bytes > 0 else {
            throw RecordingError.invalid("복원할 원본 음성 파일을 찾을 수 없습니다.")
        }
        let metadata = stage.appendingPathComponent(RecordingInfo.fileName)
        var info = RecordingInfo(title: title, audioFile: name, createdAt: entry.date)
        if fm.fileExists(atPath: metadata.path) {
            info = try JSONDecoder().decode(RecordingInfo.self, from: RecordingInfo.readMetadata(metadata))
            guard info.audioFile == name, info.mainOffset.isFinite, info.mainOffset >= 0 else {
                throw RecordingError.invalid("백업의 편집 정보와 원본 음성이 일치하지 않습니다.")
            }
            info.title = title
        }
        _ = try await RecordingStore.duration(audio.audio)
        try Task.checkCancellation()
        guard try Identity(root) == identity, try Identity(stage) == stageID, RecordingSpace.File(audio.audio) == file,
              try entry.check(in: roots) == zip else { throw RecoveryShelf.changed }
        try JSONEncoder().encode(info).write(to: metadata, options: .atomic)
        try RecordingDestination.syncDirectory(stage)
        try Task.checkCancellation()
        guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try RecordingDestination.syncDirectory(root)
        guard try Identity(root) == identity, try Identity(destination) == stageID else { throw RecoveryShelf.changed }
        return try RecordingStore.recording(in: destination)
    }
}
