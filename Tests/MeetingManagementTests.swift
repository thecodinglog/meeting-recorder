import Foundation
import Testing
@testable import MeetingRecorder

struct MeetingManagementTests {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingManagement-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test @MainActor func templateChangesPersistWithoutLeakingPrivateBookmarks() throws {
        let suite = "MeetingManagement-\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let notes = MeetingNotesModel(preferences: preferences)
        #expect(notes.templates.all.count == 6)
        #expect(throws: RecordingError.self) { try notes.removeTemplate(MeetingTemplates.general) }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("전체.m4a"))
        try RecordingBookmarks.save([.init(time: 30, note: "개인 메모")], in: folder)
        var custom = MeetingTemplate(id: UUID().uuidString, name: "상담", instructions: "상담 목표를 정리하세요.")
        try notes.saveTemplate(custom)
        custom.instructions = "준비할 자료를 정리하세요."
        try notes.saveTemplate(custom)
        #expect(notes.templates.all.count == 7)
        let reopened = MeetingNotesModel(preferences: preferences)
        #expect(reopened.templateID == custom.id)
        #expect(reopened.minutesRequest(in: folder).contains(custom.instructions))
        #expect(!reopened.minutesRequest(in: folder).contains("개인 메모"))
        reopened.includeBookmarks = true
        #expect(reopened.minutesRequest(in: folder).contains("[00:00:30] 개인 메모"))
        reopened.load(try RecordingStore.recording(in: folder))
        #expect(!reopened.includeBookmarks)
        try reopened.removeTemplate(custom)
        #expect(reopened.templateID == MeetingTemplates.general.id)
        #expect(MeetingNotesModel(preferences: preferences).templates.all.count == 6)
    }

    @Test func readsMinutesAndMatchesOwnersWithoutGuessingDates() throws {
        let summary = MeetingSummary("""
        ## 결정 사항
        - 원안대로 진행 [00:01:43]
        ## 후속 할 일
        | 작업 | 담당자 | 기한 | 근거 시각 |
        | --- | --- | --- | --- |
        | 검토 | **민수** (개발) | 2026-12-14 | [01:02:03] |
        | 자료 전달 | 나 | 금요일 | 미확인 |
        | 일정 확인 | 가희·민수 | 2026년 2월 30일 | [00:01:10] |
        """)
        #expect(summary.decisions == ["원안대로 진행 [00:01:43]"])
        try #require(summary.tasks.count == 3)
        let first = summary.tasks[0]
        #expect(first.title == "검토")
        #expect(first.seconds == 3723)
        #expect(first.due != nil)
        #expect(first.belongs(to: "민수"))
        #expect(!first.belongs(to: "민"))
        #expect(summary.tasks[1].belongs(to: ""))
        #expect(summary.tasks[1].seconds == nil)
        #expect(summary.tasks[1].due == nil)
        #expect(summary.tasks[1].deadline == "금요일")
        #expect(summary.tasks[2].belongs(to: "민수"))
        #expect(summary.tasks[2].due == nil)
    }

    @Test func storesCompletionAndClassificationAlongsideMovedRecording() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("원본")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        try Data().write(to: original.appendingPathComponent("전체.m4a"))
        let markdown = """
        ## 4. 결정 사항
        없음
        ## 5. 후속 할 일
        | 담당자 | 작업 | 기한 | 근거 |
        | :--- | --- | ---: | --- |
        | 현수 | 시연 준비 | 미정 | 0:00:20 |
        """
        let summary = MeetingSummary(markdown)
        #expect(summary.decisions.isEmpty)
        let task = try #require(summary.tasks.first)
        #expect(task.title == "시연 준비")
        #expect(task.seconds == 20)
        try markdown.write(to: original.appendingPathComponent(MeetingDocuments.minutesName), atomically: true, encoding: .utf8)
        try MeetingProject.assign("  전시회  ", in: original)
        var state = MeetingTaskState()
        state.completed.insert(task.id)
        state.exported.insert(task.id)
        try state.save(in: original)
        let moved = root.appendingPathComponent("새 이름")
        try FileManager.default.moveItem(at: original, to: moved)
        let recording = try RecordingStore.recording(in: moved)
        let rows = try await MeetingManagementEntry.load([recording], minutes: [recording.folder])
        let row = try #require(rows.first)
        #expect(row.project == "전시회")
        #expect(row.issue == nil)
        #expect(row.summary.tasks == [task])
        #expect(row.state.completed.contains(task.id))
        #expect(row.state.exported.contains(task.id))
        try MeetingProject.assign("", in: moved)
        #expect(try MeetingProject.load(in: moved).isEmpty)
    }

    @Test func oversizedMinutesDoNotPreventOtherMeetingsFromLoading() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("전체.m4a"))
        try Data(count: 1_024 * 1_024 + 1).write(to: folder.appendingPathComponent(MeetingDocuments.minutesName))
        let record = try RecordingStore.recording(in: folder)
        let entries = try await MeetingManagementEntry.load([record], minutes: [record.folder])
        #expect(entries.first?.issue != nil)
        #expect(entries.first?.summary.tasks.isEmpty == true)
    }
}
