import Foundation
import Testing
@testable import MeetingRecorder

struct DocumentRevisionTests {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Revisions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    private func recording(_ name: String, in root: URL, outdated: Bool = false) throws -> SavedRecording {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return SavedRecording(folder: folder, title: name, audio: folder.appendingPathComponent("전체.m4a"),
                              createdAt: Date(), mainOffset: 0, transcriptOutdated: outdated)
    }

    @Test @MainActor func coalescedRevisionsHaveBoundedHistoryAndFullRefreshInvalidatesIt() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try recording("회의1", in: root)
        let second = try recording("회의2", in: root)
        for item in [first, second] {
            try Data().write(to: item.audio)
            try Data().write(to: item.folder.appendingPathComponent(MeetingDocuments.minutesName))
        }
        let library = RecordingLibrary(baseFolder: root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        let before = library.documentRevision
        #expect(library.documentChanges(since: before) == [])
        let file = first.folder.appendingPathComponent(MeetingDocuments.minutesName)
        await library.refreshDocument(at: file)
        let middle = library.documentRevision
        await library.refreshDocument(at: second.folder.appendingPathComponent(MeetingDocuments.minutesName))
        #expect(library.documentChanges(since: before) == [first.id, second.id])
        #expect(library.documentChanges(since: middle) == [second.id])
        for _ in 0..<63 { await library.refreshDocument(at: file) }
        #expect(library.documentChanges(since: before) == nil)
        #expect(library.documentChanges(since: middle) == [first.id, second.id])
        library.refreshTranscripts()
        #expect(library.documentChanges(since: middle) == nil)
    }
}
