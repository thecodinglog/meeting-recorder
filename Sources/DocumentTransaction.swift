import Foundation
import Darwin

/// 전사·회의록의 본문과 메타데이터를 교체하기 전에 이전 버전을 함께 보관한다.
/// 교체 도중 종료되면 다음 실행이나 읽기 때 이전 버전을 복원한다.
enum DocumentTransaction {
    private static let pending = ".meeting-documents-pending"
    private static let allowed = Set([MeetingDocuments.transcriptName, MeetingDocuments.dataName,
                                      MeetingDocuments.minutesName, MeetingDocuments.metadataName, MeetingMinutesHistory.fileName,
                                      MeetingDocuments.speakersName, MeetingDocuments.originalTextName,
                                      MeetingDocuments.originalDataName,
                                      RecordingInfo.fileName, QueueReceipt.fileName])
    private static let fm = FileManager.default

    static func save(_ files: [(String, Data)], in folder: URL, validate: (() throws -> Void)? = nil) throws {
        var files = files
        // 문서와 같은 트랜잭션으로 작업 완료를 기록한다. 큐 정리 전에 종료돼도 재실행하지 않는다.
        if let id = QueueReceipt.current {
            files.append((QueueReceipt.fileName, Data(id.uuidString.utf8)))
        }
        try exclusively(in: folder) {
            try rollback(in: folder)
            let stage = temporary(in: folder)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: stage) }
            for (name, data) in files {
                guard allowed.contains(name) else { throw RecordingError.invalid("저장할 문서 이름을 확인하세요.") }
                let target = folder.appendingPathComponent(name)
                if fm.fileExists(atPath: target.path) {
                    try checkFile(target)
                    try fm.copyItem(at: target, to: stage.appendingPathComponent("old-" + name))
                } else {
                    try Data().write(to: stage.appendingPathComponent("absent-" + name))
                }
                try data.write(to: stage.appendingPathComponent("new-" + name))
            }
            let journal = folder.appendingPathComponent(pending)
            try Data().write(to: stage.appendingPathComponent("v1"))
            try validate?()
            try fm.moveItem(at: stage, to: journal)
            do {
                for (name, _) in files {
                    try replace(journal.appendingPathComponent("new-" + name), folder.appendingPathComponent(name))
                }
                // 완료 표시 후 정리 중에 종료돼도 다음 실행에서 되돌리지 않는다.
                try fm.moveItem(at: journal, to: stage)
            } catch {
                try rollback(in: folder)
                throw error
            }
        }
    }

    static func repair(in folder: URL) throws {
        guard fm.fileExists(atPath: folder.appendingPathComponent(pending).path) else { return }
        try exclusively(in: folder) { try rollback(in: folder) }
    }

    private static func rollback(in folder: URL) throws {
        let journal = folder.appendingPathComponent(pending)
        guard fm.fileExists(atPath: journal.path) else { return }
        let values = try journal.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true,
              fm.fileExists(atPath: journal.appendingPathComponent("v1").path) else {
            throw RecordingError.invalid("문서 복구 폴더를 확인하세요.")
        }
        for name in allowed where !fm.fileExists(atPath: journal.appendingPathComponent("new-" + name).path) {
            let old = journal.appendingPathComponent("old-" + name)
            let target = folder.appendingPathComponent(name)
            if fm.fileExists(atPath: old.path) {
                try checkFile(old)
                try replace(old, target)
            } else if fm.fileExists(atPath: journal.appendingPathComponent("absent-" + name).path),
                      fm.fileExists(atPath: target.path) {
                try checkFile(target)
                try fm.removeItem(at: target)
            }
        }
        let discarded = temporary(in: folder)
        try fm.moveItem(at: journal, to: discarded)
        try? fm.removeItem(at: discarded)
    }

    private static func temporary(in folder: URL) -> URL {
        folder.appendingPathComponent(".문서-\(UUID().uuidString)", isDirectory: true)
    }

    private static func checkFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw RecordingError.invalid("같은 이름의 다른 항목이 있습니다. \(url.lastPathComponent)을 확인하세요.")
        }
    }

    private static func replace(_ source: URL, _ target: URL) throws {
        guard Darwin.rename(source.path, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func exclusively(in folder: URL, _ operation: () throws -> Void) throws {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw RecordingError.invalid("이 녹음의 문서를 저장하고 있습니다. 잠시 후 다시 시도하세요.")
        }
        defer { flock(fd, LOCK_UN) }
        try operation()
    }
}
