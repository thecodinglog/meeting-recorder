import Foundation
import Testing
@testable import MeetingRecorder

struct TranscriptEditTests {
    private var document: TranscriptDocument {
        TranscriptDocument(title: "주간", segments: [
            .init(start: 1.34, end: 4.56, speaker: "화자1", text: "수파 앱 안내"),
            .init(start: 5.95, end: 8.1, speaker: "화자2", text: "수파 검토"),
            .init(start: 9, end: 11.7, speaker: "화자1", text: "다음 단계")
        ], track: .microphone)
    }

    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("전체.m4a"))
        return folder
    }

    @Test func dictionaryUsesProjectOverrideAndLongestTermWithoutRecursion() async throws {
        let suite = UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        var terms = CorrectionDictionary(preferences: prefs)
        try terms.register("수파", as: "수퍼", project: "", preferences: prefs)
        try terms.register("수퍼", as: "수퍼2", project: "", preferences: prefs)
        try terms.register("수파 앱", as: "Super App", project: "", preferences: prefs)
        try terms.register("수파", as: "수퍼 A", project: "개발", preferences: prefs)
        try terms.register("수파", as: "Super", project: "개발", preferences: prefs)
        let restored = CorrectionDictionary(preferences: prefs)
        #expect(restored.rules.count == 4)
        let local = try await restored.preview(document, project: "개발")
        #expect(local.map(\.after.text) == ["Super App 안내", "Super 검토"])
        let shared = try await restored.preview(document, project: "영업")
        #expect(shared.map(\.after.text) == ["Super App 안내", "수퍼 검토"])
        #expect(shared[0].before.text == "수파 앱 안내")
        #expect(shared[0].after.start == document.segments[0].start)
        let rule = try #require(terms.rules.first { $0.project == "개발" })
        try terms.remove(rule, preferences: prefs)
        #expect(try await terms.preview(document, project: "개발") == shared)
        #expect(throws: RecordingError.self) { try terms.register(" ", as: "오류", project: "", preferences: prefs) }
    }

    @Test func savesSelectedChangesWithNamesOriginalAndStaleMinutes() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let recording = try RecordingStore.recording(in: folder)
        let output = try MeetingDocuments.saveTranscript(document, in: folder)
        let original = try Data(contentsOf: output)
        let snapshot = folder.appendingPathComponent(MeetingDocuments.originalTextName)
        let json = folder.appendingPathComponent(MeetingDocuments.originalDataName)
        let data = try Data(contentsOf: json)
        let profiles = [SpeakerProfile(id: "화자1", name: "김대표", role: "대표"), SpeakerProfile(id: "화자2", name: "기획")]
        try MeetingDocuments.saveProfiles(profiles, document: document, in: folder)
        let meta = MeetingDocuments.MinutesMetadata(fingerprint: MeetingDocuments.fingerprint(document, profiles: profiles),
                                                     provider: "예시", model: "", createdAt: Date())
        try JSONEncoder().encode(meta).write(to: folder.appendingPathComponent(MeetingDocuments.metadataName))
        let edit = try TranscriptChange.edit(document, index: 0, text: "Super App", speaker: "화자2")
        _ = try await TranscriptEdit.save([edit], document: document, profiles: profiles, recording: recording)
        let updated = try MeetingDocuments.load(in: folder, title: recording.title)
        #expect(updated.segments[0].text == "Super App")
        #expect(updated.segments[0].speaker == "화자2")
        #expect(updated.segments[0].end == document.segments[0].end)
        #expect(updated.segments[1] == document.segments[1])
        #expect(updated.track == document.track)
        let names = MeetingDocuments.profiles(for: updated, in: folder)
        #expect(names.map(\.displayName) == ["기획", "김대표"])
        #expect(!MeetingDocuments.minutesAreCurrent(document: updated, profiles: names, in: folder))
        let next = try TranscriptChange.edit(updated, index: 1, text: "새 내용", speaker: "화자2")
        _ = try await TranscriptEdit.save([next], document: updated, profiles: names, recording: recording)
        #expect(try Data(contentsOf: snapshot) == original)
        #expect(try Data(contentsOf: json) == data)
        #expect(try String(contentsOf: output, encoding: .utf8).contains("새 내용"))
        await #expect(throws: RecordingError.self) {
            try await TranscriptEdit.save([edit], document: document, profiles: profiles, recording: recording)
        }
    }

    @Test func readsLaterExternalTextWithoutLosingPreciseTimesOrProfiles() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try MeetingDocuments.saveTranscript(document, in: folder)
        let profiles = [SpeakerProfile(id: "화자1", name: "민수")]
        try MeetingDocuments.saveProfiles(profiles, document: document, in: folder)
        let newText = document.text().replacingOccurrences(of: "수파 앱", with: "슈퍼앱")
        try newText.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 10)], ofItemAtPath: file.path)
        let updated = try MeetingDocuments.load(in: folder, title: document.title)
        #expect(updated.segments[0].text == "슈퍼앱 안내")
        #expect(updated.segments[0].start == 1.34)
        #expect(updated.segments[0].end == 4.56)
        #expect(MeetingDocuments.profiles(for: updated, in: folder).first?.name == "민수")
        let previous = try TranscriptChange.edit(document, index: 1, text: "새로 저장", speaker: "화자1")
        let recording = try RecordingStore.recording(in: folder)
        await #expect(throws: RecordingError.self) {
            try await TranscriptEdit.save([previous], document: document, profiles: [], recording: recording)
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == newText)
    }

    @Test func legacyTranscriptPreservesItsOriginalBytesAndRollsBackOnConflict() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let legacy = folder.appendingPathComponent(MeetingDocuments.legacyTranscriptName)
        let original = Data("회의록 · 2024\n[00:00:01] 나: 첫 발화\n".utf8)
        try original.write(to: legacy)
        let recording = try RecordingStore.recording(in: folder)
        let old = try MeetingDocuments.load(in: folder, title: recording.title)
        let edit = try TranscriptChange.edit(old, index: 0, text: "수정", speaker: "상대")
        let conflict = folder.appendingPathComponent(MeetingDocuments.speakersName)
        try FileManager.default.createDirectory(at: conflict, withIntermediateDirectories: false)
        await #expect(throws: RecordingError.self) {
            try await TranscriptEdit.save([edit], document: old, profiles: [], recording: recording)
        }
        #expect(MeetingDocuments.transcriptURL(in: folder) == legacy)
        try FileManager.default.removeItem(at: conflict)
        _ = try await TranscriptEdit.save([edit], document: old, profiles: [], recording: recording)
        #expect(try Data(contentsOf: folder.appendingPathComponent(MeetingDocuments.originalTextName)) == original)
        #expect(try MeetingDocuments.load(in: folder, title: recording.title).segments[0].speaker == "상대")
        #expect(MeetingDocuments.derivedNames.contains(MeetingDocuments.originalDataName))
        #expect(MeetingDocuments.derivedNames.contains(MeetingDocuments.originalTextName))
    }
}
