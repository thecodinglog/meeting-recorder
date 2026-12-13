import Foundation
import Testing
@testable import MeetingRecorder

struct MeetingMemoTests {
    private func recording() throws -> SavedRecording {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data().write(to: root.appendingPathComponent("전체.m4a"))
        return try RecordingStore.recording(in: root)
    }

    @Test func tagsNormalizeDuplicatesAndEnforceLimits() throws {
        let memo = try MeetingMemo(text: "  회의 내용\n", tagInput: " #인사, #자료，인사\n#Report report ")
        #expect(memo.text == "회의 내용")
        #expect(memo.tags == ["인사", "자료", "Report"])
        #expect(memo.tagLine == "#인사 #자료 #Report")
        #expect(throws: RecordingError.self) {
            try MeetingMemo(text: String(repeating: "문", count: MeetingMemo.textLimit + 1), tagInput: "")
        }
        #expect(throws: RecordingError.self) {
            try MeetingMemo(text: "", tagInput: (0...MeetingMemo.tagLimit).map { "#태그\($0)" }.joined(separator: " "))
        }
        #expect(throws: RecordingError.self) {
            try MeetingMemo(text: "", tagInput: String(repeating: "글", count: MeetingMemo.tagLength + 1))
        }
        #expect(!MeetingDocuments.derivedNames.contains(MeetingMemo.fileName))
    }

    @Test func memoIsSearchableBeforeTranscriptionAndAnEditInvalidatesBothSearches() async throws {
        let item = try recording()
        defer { try? FileManager.default.removeItem(at: item.folder) }
        try MeetingProject.assign("예산", in: item.folder)
        let memo = try MeetingMemo(text: "분기 결산자료", tagInput: "#재무 #경영관리")
        try memo.save(for: item, replacing: MeetingMemo())
        let index = RecordingSearchIndex()
        let entries = try await MeetingManagementEntry.load([item], minutes: [])
        let revision = UUID()
        for query in ["결산자료", "#경영관리"] {
            let hits = try await index.search(query, in: [item], revision: revision)
            #expect(hits.first?.source == "메모·태그")
            let project = try await MeetingProjectSearch.search(query, scope: .all, project: "예산",
                                                               entries: entries, transcripts: [:], minutes: [])
            #expect(project.hits.map(\.id) == [item.id])
            #expect(project.hits.first?.source == "메모·태그")
            #expect(project.hits.first?.file == nil)
        }
        let replacement = try MeetingMemo(text: "최종 승인", tagInput: "#회계")
        try replacement.save(for: item, replacing: memo)
        let hits = try await index.search("결산자료", in: [item], revision: UUID())
        #expect(hits.isEmpty)
        let matches = try await MeetingProjectSearch.search("회계", scope: .memo, project: "예산",
                                                           entries: entries, transcripts: [:], minutes: [])
        #expect(matches.hits.first?.id == item.id)
        #expect(throws: RecordingError.self) { try MeetingMemo().save(for: item, replacing: memo) }
        #expect(try MeetingMemo.load(in: item.folder) == replacement)
        try MeetingMemo().save(for: item, replacing: replacement)
        #expect(try MeetingMemo.load(in: item.folder).isEmpty)
    }

    @Test func aDamagedMemoCannotBeSilentlyOverwrittenOrIndexedAsRawJSON() async throws {
        let item = try recording()
        defer { try? FileManager.default.removeItem(at: item.folder) }
        let file = item.folder.appendingPathComponent(MeetingMemo.fileName)
        let damaged = Data("{\"기밀키워드\":true}".utf8)
        try damaged.write(to: file)
        #expect(throws: (any Error).self) {
            try MeetingMemo(text: "다른 값", tagInput: "").save(for: item, replacing: MeetingMemo())
        }
        #expect(try Data(contentsOf: file) == damaged)
        let hits = try await RecordingSearchIndex().search("기밀키워드", in: [item], revision: UUID())
        #expect(hits.isEmpty)
    }
}
