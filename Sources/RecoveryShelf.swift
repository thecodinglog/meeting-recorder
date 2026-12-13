import Foundation

/// 복구함을 열거나 디스크 연결 상태가 바뀔 때만 목록을 읽는다. PCM은 실제 복구 시에만 연다.
struct RecoveryShelf: Sendable {
    typealias Identity = RecordingDestination.Identity
    static let changed = RecordingError.invalid("녹음이나 저장 위치가 변경되었습니다. 복구함을 새로 고친 뒤 다시 시도하세요.")

    struct Entry: Identifiable, Equatable, Sendable {
        let folder: URL
        let identity: Identity
        let journal: Identity?
        let files: [RecordingSpace.File]
        let recording: SavedRecording?
        let retry: RecordingDestination.RetryTarget?
        var id: URL { folder }
        var title: String { recording?.title ?? folder.lastPathComponent }
        var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

        static func interrupted(_ original: URL) throws -> Self {
            let folder = original.resolvingSymlinksInPath().standardizedFileURL
            guard folder.path == original.path else { throw changed }
            let directory = folder.appendingPathComponent(RecordingJournal.directoryName, isDirectory: true)
            let journal = try Identity(directory)
            let files = try RecordingJournal.names.compactMap { name, _ -> RecordingSpace.File? in
                let file = directory.appendingPathComponent(name + ".pcm")
                guard FileManager.default.fileExists(atPath: file.path) else { return nil }
                guard let input = RecordingSpace.File(file) else { throw changed }
                return input
            }
            return try Self(folder: folder, identity: Identity(folder), journal: journal, files: files,
                            recording: nil, retry: nil)
        }

        static func local(_ original: URL) throws -> Self {
            let folder = original.resolvingSymlinksInPath().standardizedFileURL
            guard folder.path == original.path else { throw changed }
            let recording = try RecordingStore.recording(in: folder)
            guard let audio = RecordingSpace.File(recording.audio) else { throw changed }
            return try Self(folder: folder, identity: Identity(folder), journal: nil, files: [audio],
                            recording: recording, retry: RecordingDestination.RetryTarget.read(in: folder))
        }
    }

    private(set) var entries: [Entry] = []
    private(set) var targets: [URL: Identity] = [:]
    private(set) var warnings: [String] = []

    static func scan(roots: Set<URL>, protectedRoot: URL = RecordingDestination.localRoot) async -> Self {
        let fm = FileManager.default
        var result = Self()
        for root in roots {
            guard !Task.isCancelled else { break }
            guard root.resolvingSymlinksInPath().standardizedFileURL.path == root.path,
                  fm.fileExists(atPath: root.path) else { continue }
            let local = root.path == protectedRoot.path
            if !local, fm.isWritableFile(atPath: root.path) { result.targets[root] = try? Identity(root) }
            do {
                let folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                         options: .skipsHiddenFiles)
                for child in folders {
                    guard !Task.isCancelled else { break }
                    guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                          values.isDirectory == true, values.isSymbolicLink != true, child.lastPathComponent != "백업" else { continue }
                    // macOS의 열거 결과는 /private/var, 등록 위치는 /var로 표시될 수 있다.
                    let folder = root.appendingPathComponent(child.lastPathComponent, isDirectory: true)
                    do {
                        if RecordingRecovery.isPending(in: folder) {
                            result.entries.append(try Entry.interrupted(folder))
                        } else if local, (try? fm.contentsOfDirectory(atPath: folder.path).contains(where: {
                            $0.lowercased().hasSuffix(".m4a")
                        })) == true {
                            result.entries.append(try Entry.local(folder))
                        }
                    } catch { result.warnings.append("\(folder.lastPathComponent) · \(error.localizedDescription)") }
                }
            } catch { result.warnings.append("\(root.path) · \(error.localizedDescription)") }
        }
        result.entries.sort { $0.folder.lastPathComponent > $1.folder.lastPathComponent }
        return result
    }

    func destinations(for entry: Entry) -> [URL] {
        let original = entry.retry
        return targets.keys.filter { root in
            guard let original, root.path == original.path, let current = targets[root] else { return true }
            return original.identity.matchesAfterMount(current)
        }.sorted { a, b in
            if a == b { return false }
            if a.path == original?.path { return true }
            if b.path == original?.path { return false }
            return a.path < b.path
        }
    }

    func perform(_ entry: Entry, to target: URL?, roots: Set<URL>,
                 protectedRoot: URL = RecordingDestination.localRoot) async throws -> URL {
        let folder = entry.folder
        guard entries.contains(entry), roots.contains(where: { $0.path == folder.deletingLastPathComponent().path }),
              folder.resolvingSymlinksInPath().standardizedFileURL.path == folder.path,
              try Identity(folder) == entry.identity else { throw Self.changed }
        if let recording = entry.recording {
            guard let target, let expected = targets[target], destinations(for: entry).contains(target),
                  try Entry.local(folder) == entry else { throw Self.changed }
            let plan = try RecordingDestination(retrying: recording, protectedRoot: protectedRoot,
                                                root: target, roots: roots, expected: expected)
            return try await plan.publish()
        }
        guard try Entry.interrupted(folder) == entry else { throw Self.changed }
        try DocumentTransaction.repair(in: folder)
        guard let result = try await RecordingRecovery.recoverDestination(folder, to: target, expected: entry) else {
            throw RecordingError.invalid("다른 녹음이나 복구가 진행 중이거나 원본을 찾을 수 없습니다.")
        }
        return result
    }
}
