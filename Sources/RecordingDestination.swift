import Foundation
import Darwin
import CryptoKit

/// 분리 가능한 장치에는 녹음이 끝난 뒤 완성된 파일만 게시한다.
struct RecordingDestination: Sendable {
    static var localRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MeetingRecorder/ProtectedRecordings", isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL
    }
    struct Identity: Codable, Equatable, Sendable {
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
            uuid = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        }

        func matchesAfterMount(_ other: Self) -> Bool {
            inode == other.inode && (uuid == nil ? self == other : uuid == other.uuid)
        }
    }

    struct RetryTarget: Codable, Equatable, Sendable {
        static let fileName = ".recording-destination.json"
        let path: String
        let identity: Identity

        static func read(in folder: URL) throws -> Self? {
            let file = folder.appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            return try JSONDecoder().decode(Self.self, from: RecordingInfo.readMetadata(file))
        }

        func available(in roots: Set<URL>) -> URL? {
            guard let root = roots.first(where: { $0.path == path }),
                  root.resolvingSymlinksInPath().standardizedFileURL.path == path,
                  let current = try? Identity(root), identity.matchesAfterMount(current) else { return nil }
            return root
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
        if protectedRoot != nil {
            let retry = RetryTarget(path: root.path, identity: targetIdentity)
            do {
                try JSONEncoder().encode(retry).write(to: working.appendingPathComponent(RetryTarget.fileName),
                                                      options: .withoutOverwriting)
            } catch {
                _ = rmdir(working.path)
                throw error
            }
        }
    }

    /// 사용자가 확인한 등록 위치만 허용한다. 같은 경로에 새로 생긴 디스크는 원래 위치로 취급하지 않는다.
    init(retrying recording: SavedRecording, protectedRoot: URL, root: URL, roots: Set<URL>,
         expected: Identity) throws {
        working = recording.folder
        guard working.deletingLastPathComponent().path == protectedRoot.path,
              working.resolvingSymlinksInPath().standardizedFileURL.path == working.path,
              try RecordingStore.recording(in: working) == recording,
              roots.contains(root), root.path != protectedRoot.path,
              !root.path.hasPrefix(protectedRoot.path + "/"),
              root.resolvingSymlinksInPath().standardizedFileURL.path == root.path,
              try Identity(root) == expected else {
            throw RecordingError.invalid("녹음이나 저장 위치가 바뀌었습니다. 복구함을 새로 고치세요.")
        }
        if let target = try RetryTarget.read(in: working), target.path == root.path,
           target.available(in: roots) == nil {
            throw RecordingError.invalid("원래 디스크와 폴더가 맞는지 확인하세요.")
        }
        sourceIdentity = try Identity(working)
        targetIdentity = expected
        destination = root.appendingPathComponent(working.lastPathComponent, isDirectory: true)
    }

    static func syncDirectory(_ directory: URL) throws {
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
        if recording.audio.lastPathComponent != "전체.m4a" {
            guard let data = try? RecordingInfo.readMetadata(working.appendingPathComponent(RecordingInfo.fileName)),
                  let info = try? JSONDecoder().decode(RecordingInfo.self, from: data),
                  info.audioFile == recording.audio.lastPathComponent
            else { throw changed }
        }
        let names = try fm.contentsOfDirectory(atPath: working.path).filter { $0 != ".DS_Store" }
        let allowed = Set(["전체.m4a", "마이크.m4a", "시스템.m4a", ".tracks.json", RecordingInfo.fileName,
                           RecordingBookmarks.fileName, RecordingQuality.fileName, RecordingStore.compactAudioName,
                           RecordingRanges.fileName, MeetingMemo.fileName, RecordingFavorite.fileName, ".meeting-project.json",
                           MeetingCaptures.fileName,
                           MeetingTransmissionLog.fileName, QueueReceipt.fileName, RetryTarget.fileName,
                           recording.audio.lastPathComponent] + MeetingDocuments.derivedNames)
        guard recording.audio.pathExtension.lowercased() == "m4a",
              !recording.audio.lastPathComponent.hasPrefix("."),
              !RecordingStore.trackNames.contains(recording.audio.lastPathComponent),
              names.contains(recording.audio.lastPathComponent),
              names.allSatisfy({ allowed.contains($0) || MeetingCaptures.isCaptureFile($0) }) else {
            throw RecordingError.invalid("전체 녹음과 폴더 안의 추가 파일을 확인하세요. Mac에 원본을 보관했습니다.")
        }
        guard !fm.fileExists(atPath: destination.path) else {
            throw RecordingError.invalid("대상에 같은 이름의 폴더가 있습니다. 녹음 이름을 바꾼 뒤 다시 시도하세요.")
        }
        let stage = root.appendingPathComponent(".meeting-save-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stageIdentity = try Identity(stage)
        defer {
            if (try? Identity(stage)) == stageIdentity { try? fm.removeItem(at: stage) }
        }
        var originals: [RecordingSpace.File] = [], copies: [RecordingSpace.File] = []
        var generatedInfo: SHA256.Digest?
        let marker = RecordingSpace.File(working.appendingPathComponent(RetryTarget.fileName))
        guard !names.contains(RetryTarget.fileName) || marker != nil else { throw changed }
        let files = names.filter { $0 != RetryTarget.fileName }
        for name in files + (files.contains(RecordingInfo.fileName) ? [] : [RecordingInfo.fileName]) {
            try Task.checkCancellation()
            let copy = stage.appendingPathComponent(name)
            if name == RecordingInfo.fileName && !files.contains(name) {
                let info = RecordingInfo(title: recording.title, audioFile: recording.audio.lastPathComponent,
                                         createdAt: recording.createdAt)
                let data = try JSONEncoder().encode(info)
                generatedInfo = SHA256.hash(data: data)
                try data.write(to: copy, options: .withoutOverwriting)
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
        var published: [RecordingSpace.File] = []
        for copy in copies {
            guard let final = RecordingSpace.File(destination.appendingPathComponent(copy.url.lastPathComponent)),
                  final.number == copy.number, final.bytes == copy.bytes, final.modified == copy.modified else { throw changed }
            published.append(final)
        }
        // 실제 공개한 경로의 파일을 다시 읽는다. 마지막 파일의 검증이 끝나기 전에는 원본을 하나도 지우지 않는다.
        try await Self.verify(published, originals: originals, generatedInfo: generatedInfo)
        try Task.checkCancellation()
        guard try Identity(root) == targetIdentity, try Identity(destination) == stageIdentity,
              try Identity(working) == sourceIdentity,
              published.allSatisfy({ RecordingSpace.File($0.url) == $0 }),
              originals.allSatisfy({ RecordingSpace.File($0.url) == $0 }),
              RecordingSpace.File(working.appendingPathComponent(RetryTarget.fileName)) == marker,
              Set(try fm.contentsOfDirectory(atPath: working.path).filter { $0 != ".DS_Store" }) == Set(names),
              !RecordingRecovery.isPending(in: working) else { throw changed }
        for file in originals where RecordingSpace.File(file.url) == file {
            try? fm.removeItem(at: file.url)
        }
        if let marker, RecordingSpace.File(marker.url) == marker { try? fm.removeItem(at: marker.url) }
        // 추가된 파일이 있다면 보존한다.
        _ = rmdir(working.path)
        return destination
    }

    private static func verify(_ published: [RecordingSpace.File], originals: [RecordingSpace.File],
                               generatedInfo: SHA256.Digest?) async throws {
        let worker = Task.detached(priority: .utility) {
            for saved in published {
                let name = saved.url.lastPathComponent
                let expected: SHA256.Digest
                if name == RecordingInfo.fileName, let generatedInfo {
                    expected = generatedInfo
                } else if let original = originals.first(where: { $0.url.lastPathComponent == name }) {
                    expected = try original.checksum()
                } else {
                    throw RecordingError.invalid("저장할 원본 목록이 바뀌었습니다. Mac에 원본을 보관했습니다.")
                }
                guard try saved.checksum() == expected else {
                    throw RecordingError.invalid("‘\(name)’의 저장 내용이 원본과 달라 Mac에 원본을 보관했습니다. 대상 폴더를 확인하세요.")
                }
            }
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

extension RecordingSpace.File {
    /// 파일을 열기 전과 읽기를 마친 후에 같은 파일인지 확인한다. 링크와 장치 파일은 따라가지 않는다.
    func readChecked<T>(_ body: (FileHandle) throws -> T) throws -> T {
        let changed = RecordingError.invalid("‘\(url.lastPathComponent)’ 파일이 변경됐거나 읽을 수 없습니다.")
        try Task.checkCancellation()
        guard Self(url) == self else { throw changed }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw changed }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              before.st_ino == number, before.st_size == bytes else { throw changed }
        let result = try body(handle)
        guard fstat(fd, &after) == 0, after.st_size == bytes, after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec, Self(url) == self else { throw changed }
        return result
    }

    func checksum() throws -> SHA256.Digest {
        try readChecked { input in
            var digest = SHA256()
            var remaining = bytes
            var pace = FileProcessingPace()
            while remaining > 0 {
                try pace.checkpoint()
                try autoreleasepool {
                    guard let block = try input.read(upToCount: Int(min(remaining, 256 * 1_024))), !block.isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    digest.update(data: block)
                    remaining -= Int64(block.count)
                }
            }
            return digest.finalize()
        }
    }
}
