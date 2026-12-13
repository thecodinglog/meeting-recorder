import Darwin
import Foundation

enum QueueReceipt {
    @TaskLocal static var current: UUID?
    static let fileName = ".queue-completed"

    static func exists(for id: UUID, in folder: URL) -> Bool {
        let file = folder.appendingPathComponent(fileName)
        guard let data = try? RecordingInfo.readMetadata(file) else { return false }
        return data == Data(id.uuidString.utf8)
    }
}

/// 작업에 필요한 경로와 전사 옵션만 기록한다. 회의록은 경로와 검토 필요 여부만 복원한다.
struct QueueEntry: Codable, Equatable {
    var id: UUID
    var source: URL
    var minutes: Bool
    var isFolder: Bool
    var destination: URL?
    var library: URL?
    var track: TranscriptionTrack?
    var engine: String?
    var maxSpeakers: Int?

    /// 외부 녹음은 가져오기가 끝난 뒤 앱이 보관하는 녹음 폴더에서 바로 이어간다.
    var resumeURL: URL { destination ?? source }
}

/// 시작 시 한 번만 읽고, 이후에는 큐의 구성이나 가져오기 위치가 바뀔 때만 쓴다.
final class QueueJournal {
    static let defaultDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MeetingRecorder/WorkQueue", isDirectory: true)
    private let file: URL
    private let descriptor: Int32
    private var previous: [QueueEntry] = []
    private static let limit = 4 * 1_024 * 1_024
    private struct Snapshot: Codable {
        var version: Int
        var entries: [QueueEntry]
    }

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        file = directory.appendingPathComponent("pending.json")
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw RecordingError.invalid("다른 회의 녹음기에서 작업 큐를 사용 중입니다. 그 앱을 종료한 뒤 다시 시도하세요.")
        }
        descriptor = fd
    }

    deinit { flock(descriptor, LOCK_UN); close(descriptor) }

    func checkpoint(_ id: UUID) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("\(id.uuidString).checkpoint")
    }

    func discardCheckpoint(_ id: UUID) {
        let url = checkpoint(id)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else { return }
        _ = unlink(url.path)
    }

    /// 정상적으로 읽은 대기열을 기준으로 완료된 작업과 취소된 작업의 임시 전사만 정리한다.
    func discardOrphans(keeping entries: [QueueEntry]) {
        let live = Set(entries.filter { !$0.minutes }.map(\.id))
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path) else { return }
        for name in names where name.hasSuffix(".checkpoint") {
            guard let id = UUID(uuidString: String(name.dropLast(".checkpoint".count))),
                  name == checkpoint(id).lastPathComponent, !live.contains(id) else { continue }
            discardCheckpoint(id)
        }
    }

    func read(in roots: [URL]) throws -> [QueueEntry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let count = attrs[.size] as? Int, count <= Self.limit else { throw CocoaError(.fileReadCorruptFile) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: count + 1), bytes.count == count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: bytes)
        let entries = snapshot.entries
        guard snapshot.version == 1, Set(entries.map(\.id)).count == entries.count,
              entries.allSatisfy({ entry in
                  [entry.source, entry.destination, entry.library].compactMap { $0 }
                      .allSatisfy { $0.isFileURL && $0.path.hasPrefix("/") }
              }) else { throw CocoaError(.fileReadCorruptFile) }
        previous = entries
        let paths = Set(roots.map { $0.standardizedFileURL.path })
        return try entries.filter { entry in
            if let root = entry.library, !paths.contains(root.standardizedFileURL.path) {
                throw RecordingError.invalid("저장 위치를 다시 연결한 뒤 작업 큐를 여세요.")
            }
            guard let folder = entry.destination else { return true }
            guard paths.contains(folder.deletingLastPathComponent().standardizedFileURL.path),
                  !folder.lastPathComponent.hasPrefix("."), folder.lastPathComponent != "백업",
                  (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                throw RecordingError.invalid("작업 큐에 저장된 녹음 위치를 확인하세요.")
            }
            guard FileManager.default.fileExists(atPath: folder.path) else { return true }
            try DocumentTransaction.repair(in: folder)
            return !QueueReceipt.exists(for: entry.id, in: folder)
        }
    }

    func save(_ entries: [QueueEntry]) throws {
        guard entries != previous else { return }
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        } else {
            let bytes = try JSONEncoder().encode(Snapshot(version: 1, entries: entries))
            guard bytes.count <= Self.limit else {
                throw RecordingError.invalid("작업 큐가 너무 큽니다. 일부 항목을 취소하고 다시 시도하세요.")
            }
            try bytes.write(to: file, options: .atomic)
        }
        previous = entries
    }
}
