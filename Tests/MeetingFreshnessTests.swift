import Foundation
import Testing
@testable import MeetingRecorder

struct MeetingFreshnessTests {
    private func recording() throws -> SavedRecording {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("전체.m4a"))
        return try RecordingStore.recording(in: folder)
    }

    private func transcript(_ text: String, of item: SavedRecording) throws -> TranscriptDocument {
        let document = TranscriptDocument(title: item.title, segments: [
            .init(start: 1, end: 5, speaker: "화자1", text: text)
        ])
        _ = try MeetingDocuments.saveTranscript(document, in: item.folder)
        return document
    }

    private func generate(for recording: SavedRecording) async throws {
        let request = MeetingMinutesRequest(title: recording.title, provider: .codex, model: "model-test", extraRequest: "지시문비밀")
        _ = try await request.run(in: recording.folder, progress: { _ in }) { _, _, _, _, _, _ in "회의록 본문" }
    }

    @Test @MainActor func statusTracksSpeakerDraftAndSavedChangesWithoutRetainingSourceText() async throws {
        let item = try recording()
        defer { try? FileManager.default.removeItem(at: item.folder) }
        let document = try transcript("전사본문비밀", of: item)
        let profiles = [SpeakerProfile(id: "화자1", name: "이름비밀", role: "역할비밀")]
        try MeetingDocuments.saveProfiles(profiles, document: document, in: item.folder)
        try await generate(for: item)
        let notes = MeetingNotesModel()
        notes.load(item)
        #expect(notes.freshness == .current)
        #expect(notes.freshness.warning == nil)
        notes.profiles[0].name += "수정"
        #expect(notes.freshness == .speakersChanged)
        notes.profiles = profiles
        #expect(notes.freshness == .current)
        notes.profiles[0].role = "진행자"
        try notes.persistProfileChanges()
        #expect(await MeetingMinutesFreshness.check(item) == .speakersChanged)
        let raw = try String(contentsOf: item.folder.appendingPathComponent(MeetingDocuments.metadataName), encoding: .utf8)
        #expect(raw.contains("transcriptFingerprint"))
        #expect(raw.contains("speakerFingerprint"))
        #expect(!raw.contains("비밀"))
    }

    @Test func transcriptChangesAndRestorationUseTheOriginalFingerprints() async throws {
        let item = try recording()
        defer { try? FileManager.default.removeItem(at: item.folder) }
        _ = try transcript("첫 전사", of: item)
        try await generate(for: item)
        #expect(await MeetingMinutesFreshness.check(item) == .current)
        _ = try transcript("수정한 전사", of: item)
        #expect(await MeetingMinutesFreshness.check(item) == .transcriptChanged)
        try await generate(for: item)
        #expect(await MeetingMinutesFreshness.check(item) == .current)
        let history = try MeetingMinutesHistory.load(in: item.folder)
        let prior = try #require(history.previous.first)
        _ = try await history.restore(prior.id, recording: item)
        #expect(await MeetingMinutesFreshness.check(item) == .transcriptChanged)
    }

    @Test func legacyCombinedDigestCanProveFreshnessButNotReasonForMismatch() async throws {
        let item = try recording()
        defer { try? FileManager.default.removeItem(at: item.folder) }
        let document = try transcript("회의 내용", of: item)
        let old = MeetingDocuments.MinutesMetadata(fingerprint: MeetingDocuments.fingerprint(document),
                                                    provider: "codex", model: "", createdAt: Date())
        _ = try MeetingMinutesHistory.save("이전 버전 회의록", metadata: old, in: item.folder)
        #expect(await MeetingMinutesFreshness.check(item) == .current)
        try MeetingDocuments.saveProfiles([SpeakerProfile(id: "화자1", name: "수정")], document: document, in: item.folder)
        #expect(await MeetingMinutesFreshness.check(item) == .unknown)
        try Data("손상".utf8).write(to: item.folder.appendingPathComponent(MeetingDocuments.metadataName))
        #expect(await MeetingMinutesFreshness.check(item) == .unknown)
        #expect(MeetingMinutesFreshness.unknown.warning != nil)
    }

    @Test func comparisonShowsTwoLocalWarningsAndKeepsMemosOutOfThePrompt() async throws {
        let first = try recording()
        defer { try? FileManager.default.removeItem(at: first.folder) }
        let second = try recording()
        defer { try? FileManager.default.removeItem(at: second.folder) }
        for item in [first, second] {
            _ = try transcript("최초 내용", of: item)
            try MeetingProject.assign("가상 회의", in: item.folder)
            try MeetingMemo(text: "로컬메모", tagInput: "#개인태그").save(for: item, replacing: MeetingMemo())
            try await generate(for: item)
        }
        _ = try transcript("전사 수정", of: first)
        let document = try MeetingDocuments.load(in: second.folder, title: second.title)
        try MeetingDocuments.saveProfiles([SpeakerProfile(id: "화자1", role: "진행")], document: document, in: second.folder)
        let result = try await MeetingComparison.prepare(previous: first, current: second, rules: MeetingPrivacy())
        #expect(result.warnings.count == 2)
        #expect(result.warnings.first?.contains("전사가 변경") == true)
        #expect(result.warnings.last?.contains("화자 이름") == true)
        #expect(!result.prompt.contains("로컬메모"))
        #expect(!result.prompt.contains("개인태그"))
        #expect(!result.prompt.contains("전사가 변경"))
    }
}
