import Foundation
import Testing
@testable import MeetingRecorder

struct MeetingTemplateTests {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingTemplate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test @MainActor func templateChangesPersistAndResetOnRemoval() throws {
        let suite = "MeetingTemplate-\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let notes = MeetingNotesModel(preferences: preferences)
        #expect(notes.templates.all.count == 6)
        #expect(throws: RecordingError.self) { try notes.removeTemplate(MeetingTemplates.general) }
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("전체.m4a"))
        var custom = MeetingTemplate(id: UUID().uuidString, name: "상담", instructions: "상담 목표를 정리하세요.")
        try notes.saveTemplate(custom)
        custom.instructions = "준비할 자료를 정리하세요."
        try notes.saveTemplate(custom)
        #expect(notes.templates.all.count == 7)
        let reopened = MeetingNotesModel(preferences: preferences)
        #expect(reopened.templateID == custom.id)
        #expect(reopened.minutesRequest(in: folder).contains(custom.instructions))
        try reopened.removeTemplate(custom)
        #expect(reopened.templateID == MeetingTemplates.general.id)
        #expect(MeetingNotesModel(preferences: preferences).templates.all.count == 6)
    }
}
