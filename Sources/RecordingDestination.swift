import Foundation
import Darwin

/// 분리 가능한 장치에는 녹음이 끝난 뒤 완성된 파일만 게시한다.
struct RecordingDestination: Sendable {
    static var localRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MeetingRecorder/ProtectedRecordings", isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
    }
    private struct Identity: Equatable, Sendable {
        let volume: UInt64
        let inode: UInt64
        let uuid: String?

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  let device = attributes[.systemNumber] as? UInt64,
                  let number = attributes[.systemFileNumber] as? UInt64 else {
                throw RecordingError.invalid("저장 폴더를 확인할 수 없습니다.")
            }
            volume = device
            inode = number
            uuid = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        }
    }
    let working: URL
    private let destination: URL
    private let sourceIdentity: Identity
    private let targetIdentity: Identity
    var protected: Bool { working != destination }

    static func needsProtection(_ root: URL) -> Bool {
        let values = try? root.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey, .volumeIsRemovableKey])
        return root.path.hasPrefix("/Volumes/") || values?.volumeIsInternal == false ||
            values?.volumeIsLocal == false || values?.volumeIsRemovable == true
    }

    static func capacity(_ folder: URL) -> Int64? {
        let url = URL(fileURLWithPath: folder.path)
        guard let value = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity else { return nil }
        return Int64(value)
    }

    static func estimate(root: URL, microphone: Bool, allowCreation: Bool = false) async -> Int? {
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: root.path)
        guard exists || allowCreation else { return nil }
        let available = exists ? root : root.deletingLastPathComponent()
        guard let bytes = capacity(available) else { return nil }
        if needsProtection(root), let local = capacity(fm.homeDirectoryForCurrentUser) {
            let localMinutes = RecordingAlertState.remainingMinutes(bytes: local, withMicrophone: microphone)
            let finalMinutes = Int(max(0, bytes - 64 * 1_024 * 1_024) / ((microphone ? 64_000 : 48_000) * 60))
            return min(localMinutes, finalMinutes)
        }
        return RecordingAlertState.remainingMinutes(bytes: bytes, withMicrophone: microphone)
    }

    init(root: URL, name: String, protectedRoot: URL?) throws {
        let fm = FileManager.default
        let target = root.appendingPathComponent(name, isDirectory: true)
        targetIdentity = try Identity(root)
        guard !fm.fileExists(atPath: target.path) else { throw CocoaError(.fileWriteFileExists) }
        if let protectedRoot {
            try fm.createDirectory(at: protectedRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard protectedRoot.resolvingSymlinksInPath().standardizedFileURL.path == protectedRoot.path,
                  !Self.needsProtection(protectedRoot) else {
                throw RecordingError.invalid("Mac의 임시 녹음 위치를 확인할 수 없습니다.")
            }
        }
        let workingRoot = protectedRoot ?? root
        destination = target
        working = workingRoot.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: working, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        sourceIdentity = try Identity(working)
    }

    private static func syncDirectory(_ directory: URL) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// 복사 도중 디스크가 사라지거나 같은 경로에 다른 디스크가 연결되면 Mac의 원본을 남긴다.
    func publish(afterRename: @Sendable (URL) throws -> Void = { _ in }) async throws -> URL {
        guard protected else { return working }
        let fm = FileManager.default
        let root = destination.deletingLastPathComponent()
        let changed = RecordingError.invalid("저장 폴더가 바뀌었거나 장치 연결이 끊겼습니다.")
        guard try Identity(root) == targetIdentity, try Identity(working) == sourceIdentity,
              !RecordingRecovery.isPending(in: working) else { throw changed }
        let recording = try RecordingStore.recording(in: working)
        let names = try fm.contentsOfDirectory(atPath: working.path)
        let allowed: Set<String> = ["전체.m4a", "마이크.m4a", "시스템.m4a", ".tracks.json",
                                    RecordingBookmarks.fileName, RecordingQuality.fileName]
        guard names.contains("전체.m4a"), Set(names).isSubset(of: allowed) else { throw changed }
        let stage = root.appendingPathComponent(".meeting-save-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stageIdentity = try Identity(stage)
        defer {
            if (try? Identity(stage)) == stageIdentity { try? fm.removeItem(at: stage) }
        }
        var originals: [RecordingSpace.File] = [], copies: [RecordingSpace.File] = []
        for name in names + [RecordingInfo.fileName] {
            try Task.checkCancellation()
            let copy = stage.appendingPathComponent(name)
            if name == RecordingInfo.fileName {
                let info = RecordingInfo(title: recording.title, audioFile: recording.audio.lastPathComponent,
                                         createdAt: recording.createdAt)
                try JSONEncoder().encode(info).write(to: copy, options: .withoutOverwriting)
            } else {
                let source = working.appendingPathComponent(name)
                guard let original = RecordingSpace.File(source) else { throw changed }
                try fm.copyItem(at: source, to: copy)
                guard RecordingSpace.File(copy)?.bytes == original.bytes else { throw changed }
                originals.append(original)
            }
            let handle = try FileHandle(forWritingTo: copy)
            defer { try? handle.close() }
            try handle.synchronize()
            guard let saved = RecordingSpace.File(copy) else { throw changed }
            copies.append(saved)
        }
        try Self.syncDirectory(stage)
        guard try Identity(root) == targetIdentity, try Identity(stage) == stageIdentity,
              try Identity(working) == sourceIdentity,
              originals.allSatisfy({ RecordingSpace.File($0.url) == $0 }) else { throw changed }
        guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try afterRename(destination)
        try Self.syncDirectory(root)
        guard try Identity(root) == targetIdentity, try Identity(destination) == stageIdentity,
              try Identity(working) == sourceIdentity else { throw changed }
        for copy in copies {
            guard let final = RecordingSpace.File(destination.appendingPathComponent(copy.url.lastPathComponent)),
                  final.number == copy.number, final.bytes == copy.bytes, final.modified == copy.modified else { throw changed }
        }
        for file in originals where RecordingSpace.File(file.url) == file {
            try? fm.removeItem(at: file.url)
        }
        // 추가된 파일이 있다면 보존한다.
        _ = rmdir(working.path)
        return destination
    }
}
