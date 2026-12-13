import Foundation
import Testing
@testable import MeetingRecorder

struct RecordingSearchTests {
    private func item(_ title: String, in root: URL, audioName: String = "전체.m4a") throws -> SavedRecording {
        let folder = root.appendingPathComponent(title, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent(audioName)
        try Data().write(to: audio)
        return try RecordingStore.recording(in: folder)
    }

    @Test func findsNamesDatesDocumentsAndRanksExactAboveSimilar() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let older = try item("2026-12-09_14-37-59", in: root, audioName: "Roadmap.m4a")
        let newer = try item("구매 예산", in: root)
        try "신규 프로젝트 인력 계획".write(to: older.folder.appendingPathComponent(MeetingDocuments.legacyTranscriptName),
                                          atomically: true, encoding: .utf8)
        try "프로젝투 정리".write(to: newer.folder.appendingPathComponent(MeetingDocuments.minutesName),
                                 atomically: true, encoding: .utf8)
        let items = [newer, older], index = RecordingSearchIndex(), revision = UUID()
        func hits(_ query: String) async throws -> [RecordingSearchHit] {
            try await index.search(query, in: items, revision: revision)
        }
        let ranked = try await hits("프로젝트")
        #expect(ranked.map(\.recording.folder) == [older.folder, newer.folder])
        #expect(ranked.map(\.source) == ["전사", "회의록"])
        #expect(try await hits("2026/12/09").contains { $0.recording.folder == older.folder })
        #expect(try await hits("20261209").contains { $0.recording.folder == older.folder })
        #expect(try await hits("ROADMAP").first?.recording.folder == older.folder)
        #expect(try await hits("구매예산").first?.recording.folder == newer.folder)
        #expect(try await hits("계획 신규").map(\.recording.folder) == [older.folder])
        #expect(try await hits("워크샵").isEmpty)
        #expect(try await hits("20361209").isEmpty)
    }

    @Test func refreshReplacesAndRemovesDocumentEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recording = try item("회의", in: root)
        let oldFile = recording.folder.appendingPathComponent(MeetingDocuments.legacyTranscriptName)
        let file = recording.folder.appendingPathComponent(MeetingDocuments.transcriptName)
        let minutes = recording.folder.appendingPathComponent(MeetingDocuments.minutesName)
        let index = RecordingSearchIndex()
        func hits(_ query: String, revision: UUID = UUID()) async throws -> [RecordingSearchHit] {
            try await index.search(query, in: [recording], revision: revision)
        }
        try "납기 계획".write(to: oldFile, atomically: true, encoding: .utf8)
        #expect(try await hits("납기").first?.source == "전사")
        try "신제품 안내".write(to: file, atomically: true, encoding: .utf8)
        #expect(try await hits("납기").isEmpty)
        #expect(try await hits("신제품").count == 1)
        try "출장비 승인".write(to: file, atomically: true, encoding: .utf8)
        try "방문 일정".write(to: minutes, atomically: true, encoding: .utf8)
        #expect(try await hits("출장비").count == 1)
        #expect(try await hits("방문").first?.source == "회의록")
        try FileManager.default.removeItem(at: minutes)
        #expect(try await hits("방문").isEmpty)
    }

    @Test func matchesInsertionsDeletionsUnicodeAndSpacedKoreanDates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recording = try item("Café 운영", in: root)
        let created = Calendar.current.date(from: DateComponents(year: 2024, month: 2, day: 7))!
        let info = RecordingInfo(title: recording.title, audioFile: recording.audio.lastPathComponent, createdAt: created)
        try JSONEncoder().encode(info).write(to: recording.folder.appendingPathComponent(RecordingInfo.fileName))
        let item = try RecordingStore.recording(in: recording.folder)
        try "compatibility 시제품검토".write(to: item.folder.appendingPathComponent(MeetingDocuments.minutesName),
                                         atomically: true, encoding: .utf8)
        let index = RecordingSearchIndex(), revision = UUID()
        for query in ["CAFE", "2024년 2월 7일", "20240207", "compatibili", "compaatibiility", "시제품검토안", "시품검토"] {
            #expect(try await index.search(query, in: [item], revision: revision).first?.recording.folder == item.folder)
        }
    }

    @Test func bindsDateComponentsTogetherAcrossFileNamesAndDocuments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folderName = "2026-12-09_08-24-33"
        let ninth = try item(folderName, in: root)
        let eighth = try item("보고서", in: root)
        let calendar = Calendar(identifier: .gregorian)
        func at(_ day: Int, hour: Int, recording: SavedRecording) throws -> SavedRecording {
            let date = calendar.date(from: DateComponents(timeZone: .current, year: 2026, month: 12, day: day,
                                                          hour: hour, minute: 24))!
            let info = RecordingInfo(title: recording.title, audioFile: recording.audio.lastPathComponent, createdAt: date)
            try JSONEncoder().encode(info).write(to: recording.folder.appendingPathComponent(RecordingInfo.fileName))
            return try RecordingStore.recording(in: recording.folder)
        }
        let items = [try at(9, hour: 8, recording: ninth), try at(8, hour: 14, recording: eighth)]
        try "2026년 예산 12억과 08시 일정".write(to: ninth.folder.appendingPathComponent(MeetingDocuments.minutesName),
                                              atomically: true, encoding: .utf8)
        try "마감일 2026.12.7".write(to: eighth.folder.appendingPathComponent(MeetingDocuments.transcriptName),
                                   atomically: true, encoding: .utf8)
        let index = RecordingSearchIndex(), revision = UUID()
        for query in ["2026/12/08", "2026-12-8", "2026년 12월 8일", "20261208", "2026 12 8", "2026년 12월 8일 오후 2:24"] {
            #expect(try await index.search(query, in: items, revision: revision).map(\.recording.folder) == [eighth.folder])
        }
        #expect(try await index.search("2026/12/07", in: items, revision: revision).map(\.source) == ["전사"])
        #expect(try await index.search("오전 8:24", in: items, revision: revision).map(\.recording.folder) == [ninth.folder])
        #expect(try await index.search("오전 8:09", in: items, revision: revision).isEmpty)
    }
}

extension RecordingSearchTests {
    @Test func cacheLimitKeepsLargeFilesSearchableAcrossBlocks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let small = try item("회의", in: root)
        let big = try item("장기 회의", in: root)
        let text = "시작 " + String(repeating: " ", count: 128 * 1024 - 10) + "장기계획 " +
            String(repeating: " ", count: 512 * 1024) + "마무리"
        try text.write(to: big.folder.appendingPathComponent(MeetingDocuments.transcriptName), atomically: true, encoding: .utf8)
        try "검토".write(to: small.folder.appendingPathComponent(MeetingDocuments.minutesName), atomically: true, encoding: .utf8)
        let index = RecordingSearchIndex(cacheLimit: 16)
        let revision = UUID()
        for phrase in ["마무리", "장기계획", "마무리 시작"] {
            let hits = try await index.search(phrase, in: [small, big], revision: revision)
            #expect(hits.map(\.recording.folder) == [big.folder])
            #expect(await index.cachedBytes == "검토".utf8.count)
        }
    }
}
