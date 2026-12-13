import Foundation
import Testing
@testable import MeetingRecorder

struct RecordingSpaceTests {
    /// 모든 파일과 휴지통 대역은 이 테스트만 사용하는 임시 폴더 안에 둔다.
    private struct Fixture: Sendable {
        let sandbox = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RecordingSpace-\(UUID().uuidString)", isDirectory: true)
        var root: URL { sandbox.appendingPathComponent("library", isDirectory: true) }
        var folder: URL { root.appendingPathComponent("meeting", isDirectory: true) }
        var trash: URL { sandbox.appendingPathComponent("trash", isDirectory: true) }
        var backups: URL { root.appendingPathComponent("백업", isDirectory: true) }
        var main: URL { folder.appendingPathComponent("전체.m4a") }
        var compact: URL { folder.appendingPathComponent(RecordingStore.compactAudioName) }
        var document: URL { folder.appendingPathComponent(MeetingDocuments.transcriptName) }
        var outside: URL { sandbox.appendingPathComponent("other", isDirectory: true) }
        var archive: URL { backups.appendingPathComponent(backup.archiveName) }
        var manifest: URL { backups.appendingPathComponent(backup.id.uuidString + ".backup.json") }
        var unrelated: URL { backups.appendingPathComponent("my.zip") }
        let backup = RecordingBackups.Entry(id: UUID(), createdAt: Date(), originalFolder: "meeting")

        init() throws {
            for path in [folder, trash, backups, outside] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            try Data(count: 90).write(to: main)
            try Data(count: 10).write(to: compact)
            try Data(count: 7).write(to: document)
            try Data(count: 91).write(to: outside.appendingPathComponent("전체.m4a"))
            try Data(count: 130).write(to: archive)
            try JSONEncoder().encode(backup).write(to: manifest)
            try Data(count: 700).write(to: unrelated)
        }

        func remove() { try? FileManager.default.removeItem(at: sandbox) }

        func report() async throws -> RecordingSpace {
            let recording = try RecordingStore.recording(in: folder)
            return try await RecordingSpace.scan([recording], roots: [root])
        }

        func clean(_ entries: [RecordingSpace.Entry], roots: Set<URL>? = nil) async throws {
            try await RecordingSpace.clean(entries, roots: roots ?? [root]) { item in
                guard item.path.hasPrefix(sandbox.path + "/") else { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.moveItem(at: item, to: trash.appendingPathComponent(item.lastPathComponent))
            }
        }
    }

    @Test func totalsExcludeUnknownArchivesLinksAndUnmanagedRecordings() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let link = f.folder.appendingPathComponent("linked.m4a")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.unrelated)
        let mismatch = f.backups.appendingPathComponent(UUID().uuidString + ".backup.json")
        try JSONEncoder().encode(f.backup).write(to: mismatch)
        let recordings = try [f.folder, f.outside].map(RecordingStore.recording(in:))
        let report = try await RecordingSpace.scan(recordings, roots: [f.root])
        #expect(report.recordings.count == 1)
        #expect(report.recordings.first?.bytes == 107)
        #expect(report.recordings.first?.removable?.bytes == 10)
        #expect(report.unavailable == 1)
        #expect(report.backups.count == 1)
        #expect(report.backups.first?.bytes == 130)
        #expect(report.total == 237)
        for entry in report.recordings + report.backups {
            let parent = entry.id.deletingLastPathComponent()
            let root = entry.recording == nil ? parent.deletingLastPathComponent() : parent
            #expect(root.path == f.root.path)
            #expect(entry.id.resolvingSymlinksInPath().standardizedFileURL.path == entry.id.path)
        }
        #expect(try report.recordings.first?.check(in: [f.root]).path == f.compact.path)
        #expect(try report.backups.first?.check(in: [f.root]).path == f.archive.path)
        try await f.clean(report.recordings + report.backups)
        let moved = try FileManager.default.contentsOfDirectory(atPath: f.trash.path)
        #expect(Set(moved) == [f.compact.lastPathComponent, f.archive.lastPathComponent])
        #expect(try Data(contentsOf: f.main).count == 90)
        #expect(try Data(contentsOf: f.document).count == 7)
        #expect(try Data(contentsOf: f.unrelated).count == 700)
        #expect(FileManager.default.fileExists(atPath: f.manifest.path))
        let refreshed = try await f.report()
        #expect(refreshed.total == 97)
        #expect(refreshed.backups.isEmpty)
    }

    @Test func checksWholeBatchBeforeMovingAnything() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let report = try await f.report()
        let batch = report.recordings + report.backups
        await #expect(throws: RecordingError.self) { try await f.clean(batch, roots: [f.outside]) }
        try Data(count: 14).write(to: f.archive)
        await #expect(throws: RecordingError.self) { try await f.clean(batch) }
        #expect(try Data(contentsOf: f.compact).count == 10)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.trash.path).isEmpty)
        try Data(count: 10).write(to: f.compact, options: .atomic)
        await #expect(throws: RecordingError.self) { try await f.clean(report.recordings) }
        #expect(try Data(contentsOf: f.main).count == 90)
    }

    @Test func replacedManifestOrPendingRecoveryPreventsCleanup() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let report = try await f.report()
        let foreign = RecordingBackups.Entry(id: UUID(), createdAt: Date(), originalFolder: "other")
        try JSONEncoder().encode(foreign).write(to: f.manifest, options: .atomic)
        await #expect(throws: RecordingError.self) { try await f.clean(report.backups) }
        try FileManager.default.createDirectory(at: f.folder.appendingPathComponent(RecordingJournal.directoryName),
                                                withIntermediateDirectories: false)
        await #expect(throws: RecordingError.self) { try await f.clean(report.recordings) }
        let refreshed = try await f.report()
        #expect(refreshed.recordings.first?.removable == nil)
        #expect(refreshed.backups.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.trash.path).isEmpty)
    }

    @Test func primaryAtSharePathAndAliasesCannotBeMoved() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let original = try await f.report()
        let info = RecordingInfo(title: "meeting", audioFile: RecordingStore.compactAudioName, createdAt: Date())
        let metadata = f.folder.appendingPathComponent(RecordingInfo.fileName)
        try JSONEncoder().encode(info).write(to: metadata)
        await #expect(throws: RecordingError.self) { try await f.clean(original.recordings) }
        let labeled = try await f.report()
        #expect(labeled.recordings.first?.removable == nil)
        await #expect(throws: RecordingError.self) { try await f.clean(labeled.recordings) }
        try FileManager.default.removeItem(at: metadata)
        try FileManager.default.removeItem(at: f.compact)
        try FileManager.default.linkItem(at: f.main, to: f.compact)
        let linked = try await f.report()
        #expect(linked.recordings.first?.removable == nil)
        await #expect(throws: RecordingError.self) { try await f.clean(linked.recordings) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.trash.path).isEmpty)
    }
}
