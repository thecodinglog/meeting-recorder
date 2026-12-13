import Foundation
import Testing
@testable import MeetingRecorder

struct MeetingProjectRefreshTests {
    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Projects-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    private func recording(_ name: String, in root: URL, outdated: Bool = false) throws -> SavedRecording {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return SavedRecording(folder: folder, title: name, audio: folder.appendingPathComponent("전체.m4a"),
                              createdAt: Date(), mainOffset: 0, transcriptOutdated: outdated)
    }

    @Test func oneOfThousandChangedMinutesIsReparsedAndFullRefreshReusesUnchangedSummaries() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let records = try (0..<1_000).map { index in
            let item = try recording("회의 \(index)", in: root)
            try Data("## 결정 사항\n- 초안 \(index)".utf8).write(to: item.folder.appendingPathComponent(MeetingDocuments.minutesName))
            return item
        }
        let minutes = Set(records.map(\.id))
        var parses = 0
        func parse(_ text: String) -> MeetingSummary {
            parses += 1
            return MeetingSummary(text)
        }
        let initial = try await MeetingManagementEntry.load(records, minutes: minutes, parse: parse)
        #expect(parses == 1_000)
        let changed = records[500].id
        let file = changed.appendingPathComponent(MeetingDocuments.minutesName)
        let originalDate = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        try Data("## 결정 사항\n- 확정 500".utf8).write(to: file, options: .atomic)
        if let originalDate { try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: file.path) }
        try MeetingProject.assign("시연", in: records[200].id)
        parses = 0
        let updated = try await MeetingManagementEntry.load(records, minutes: minutes, reusing: initial,
                                                            changedFolders: [changed], parse: parse)
        #expect(parses == 1)
        #expect(updated.count == 1_000)
        #expect(updated[500].summary.decisions == ["확정 500"])
        #expect(updated[499].summary.decisions == ["초안 499"])
        #expect(updated[200].project.isEmpty)
        let search = try await MeetingProjectSearch.search("초안", scope: .decisions, project: nil,
                                                           entries: updated, transcripts: [:], minutes: minutes)
        #expect(search.hits.count == MeetingProjectSearch.resultLimit)
        #expect(search.hits.first?.id == records.first?.id)
        parses = 0
        let refreshed = try await MeetingManagementEntry.load(records, minutes: minutes, reusing: updated, parse: parse)
        #expect(parses == 0)
        #expect(refreshed[200].project == "시연")
        let pruned = try await MeetingManagementEntry.load([records[500]], minutes: [], reusing: refreshed,
                                                           changedFolders: [changed], parse: parse)
        #expect(pruned.count == 1)
        #expect(pruned[0].summary.decisions.isEmpty)
        #expect(parses == 0)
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

    @Test func scopedSearchFindsCurrentActionsDecisionsAndContextOnlyInRequestedProjects() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try recording("개발팀", in: root)
        let other = try recording("영업팀", in: root)
        let outdated = try recording("편집본", in: root, outdated: true)
        let records = [first, other, outdated]
        let markdown = """
        ## 주요 논의
        자료가 PDF 형식입니다.
        ## 결정 사항
        - 계약서를 제출하기로 결정 [00:01:14]
        ## 후속 할 일
        | 작업 | 담당자 | 기한 | 근거 |
        | --- | --- | --- | --- |
        | 계약서 작성 | 지연 | 금요일 | [00:02:03] |
        """
        for item in records {
            try Data(markdown.utf8).write(to: item.folder.appendingPathComponent(MeetingDocuments.minutesName))
            try Data("이전 초안".utf8).write(to: item.folder.appendingPathComponent(".meeting-minutes-history.json"))
        }
        try MeetingProject.assign("시연", in: first.id)
        let minutes = Set(records.map(\.id))
        let entries = try await MeetingManagementEntry.load(records, minutes: minutes)
        func search(_ text: String, _ scope: MeetingProjectSearch.Scope, _ project: String?) async throws -> [MeetingProjectSearch.Hit] {
            try await MeetingProjectSearch.search(text, scope: scope, project: project, entries: entries,
                                                  transcripts: [:], minutes: minutes).hits
        }
        let scoped = try await search("계약서", .all, "시연")
        #expect(scoped.map(\.id) == [first.id])
        #expect(scoped.first?.excerpt.after.contains("제출") == true)
        #expect(scoped.first?.excerpt.seconds == 74)
        let all = try await search("계약서", .decisions, nil)
        #expect(all.map(\.id) == [first.id, other.id])
        let tasks = try await search("지연", .tasks, "")
        #expect(tasks.map(\.id) == [other.id])
        #expect(tasks.first?.task?.title == "계약서 작성")
        #expect(tasks.first?.task?.seconds == 123)
        let text = try await search("pdf", .minutes, "시연")
        #expect(text.first?.excerpt.match == "PDF")
        #expect(text.first?.excerpt.before == "자료가 ")
        let title = try await search("개발", .all, nil)
        #expect(title.map(\.id) == [first.id])
        let previous = try await search("이전 초안", .all, nil)
        #expect(previous.isEmpty)
    }

    @Test func documentScanHandlesMultibyteBlockBoundaryAndSkipsLinks() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try recording("회의", in: root)
        let link = try recording("링크", in: root)
        let file = item.folder.appendingPathComponent(MeetingDocuments.legacyTranscriptName)
        let prefix = "\n[00:05:17] 두 번째 안건 "
        let text = String(repeating: "a", count: 65_535 - prefix.utf8.count) + prefix + "설계안입니다.\n"
        try Data(text.utf8).write(to: file)
        let other = link.folder.appendingPathComponent(MeetingDocuments.transcriptName)
        try FileManager.default.createSymbolicLink(at: other, withDestinationURL: file)
        let entries = try await MeetingManagementEntry.load([link, item], minutes: [])
        let result = try await MeetingProjectSearch.search("설계안", scope: .transcript, project: nil, entries: entries,
                                                           transcripts: [link.id: other, item.id: file], minutes: [])
        #expect(result.skippedFiles == 1)
        #expect(result.hits.map(\.id) == [item.id])
        #expect(result.hits.first?.excerpt.seconds == 317)
        #expect(result.hits.first?.excerpt.after == "입니다.")
    }
}
