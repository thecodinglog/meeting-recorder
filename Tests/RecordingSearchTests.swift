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
    private func placeholders(_ count: Int, in root: URL) -> [SavedRecording] {
        (0..<count).map { i in
            let folder = root.appendingPathComponent("녹음\(i)", isDirectory: true)
            return SavedRecording(folder: folder, title: folder.lastPathComponent,
                                  audio: folder.appendingPathComponent("전체.m4a"), createdAt: Date(timeIntervalSince1970: 0),
                                  mainOffset: 0, transcriptOutdated: false)
        }
    }

    @Test func oneChangedMemoAmongOneThousandSkipsAllOtherFileChecksAndScoring() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let large = try item("장기 회의", in: root)
        let changed = try item("수정할 회의", in: root)
        let text = String(repeating: " ", count: 520 * 1_024) + "콘퍼런스"
        try text.write(to: large.folder.appendingPathComponent(MeetingDocuments.transcriptName),
                       atomically: true, encoding: .utf8)
        // 마지막 두 녹음은 512개 한도 밖에 있고, 긴 전사는 본문 캐시 한도도 넘는다.
        let items = placeholders(998, in: root) + [large, changed]
        let index = RecordingSearchIndex(cacheLimit: 16)
        let first = UUID(), next = UUID()
        let initial = try await index.search("콘퍼런스", in: items, revision: first)
        #expect(initial.map(\.recording) == [large])
        #expect(await index.lastWork == RecordingSearchIndex.Work(inspected: 1_000, scored: 1_000))
        let memo = try MeetingMemo(text: "콘퍼런스 참석", tagInput: "")
        try memo.save(for: changed, replacing: MeetingMemo())
        let hits = try await index.search("콘퍼런스", in: items, revision: next,
                                          changes: .init(since: first, folders: [changed.folder]))
        #expect(hits.map(\.recording) == [changed, large])
        #expect(hits.map(\.source) == ["메모·태그", "전사"])
        #expect(await index.lastWork == RecordingSearchIndex.Work(inspected: 1, scored: 1))
        #expect(await index.cachedScoreCount == 1_000)
        let repeated = try await index.search("콘퍼런스", in: items, revision: next)
        #expect(repeated == hits)
        #expect(await index.lastWork == RecordingSearchIndex.Work())
    }

    @Test func changedQueryReusesUnchangedIndexAndStaleRevisionForcesFullCheck() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let one = try item("첫 회의", in: root), two = try item("둘째 회의", in: root)
        let file = one.folder.appendingPathComponent(MeetingDocuments.minutesName)
        try "초안 검토".write(to: file, atomically: true, encoding: .utf8)
        let index = RecordingSearchIndex()
        let first = UUID(), next = UUID(), last = UUID()
        _ = try await index.search("초안", in: [one, two], revision: first)
        let hits = try await index.search("검토", in: [one, two], revision: next,
                                          changes: .init(since: first, folders: [two.folder]))
        #expect(hits.map(\.recording) == [one])
        #expect(await index.lastWork == RecordingSearchIndex.Work(inspected: 1, scored: 2))
        try "최종 승인".write(to: file, atomically: true, encoding: .utf8)
        let stale = try await index.search("검토", in: [one, two], revision: last,
                                           changes: .init(since: first, folders: []))
        #expect(stale.isEmpty)
        #expect(await index.lastWork == RecordingSearchIndex.Work(inspected: 2, scored: 2))
        let subset = try await index.search("검토", in: [two], revision: UUID(),
                                            changes: .init(since: last, folders: [one.folder]))
        #expect(subset.isEmpty)
        #expect(await index.cachedScoreCount == 1)
    }

    @Test func memoryPressureReleasesSearchContentsAndReopensSameQuery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let recording = try item("기획 회의", in: root)
        let file = recording.folder.appendingPathComponent(MeetingDocuments.transcriptName)
        try "일정 확인".write(to: file, atomically: true, encoding: .utf8)
        let index = RecordingSearchIndex()
        let revision = UUID()
        let original = try await index.search("일정", in: [recording], revision: revision)
        #expect(original.count == 1)
        #expect(await index.cachedBytes > 0)
        #expect(await index.cachedIndexBytes > 0)
        #expect(await index.cachedScoreCount == 1)
        await index.releaseMemory()
        #expect(await index.cachedBytes == 0)
        #expect(await index.cachedIndexBytes == 0)
        #expect(await index.cachedScoreCount == 0)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await index.search("일정", in: [recording], revision: revision)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(await index.cachedScoreCount == 0)
        try "다른 내용".write(to: file, atomically: true, encoding: .utf8)
        let resumed = try await index.search("일정", in: [recording], revision: revision)
        #expect(resumed.isEmpty)
        #expect(await index.lastWork == RecordingSearchIndex.Work(inspected: 1, scored: 1))
    }

    @Test func boundsSavedScoresAndPreservesListOrderForTies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let items = placeholders(RecordingSearchIndex.scoreLimit + 2, in: root)
        let index = RecordingSearchIndex()
        let revision = UUID()
        let initial = try await index.search("녹음", in: items, revision: revision)
        #expect(initial.map(\.recording) == items)
        #expect(await index.cachedScoreCount == RecordingSearchIndex.scoreLimit)
        let reversed = Array(items.reversed())
        let hits = try await index.search("녹음", in: reversed, revision: revision)
        #expect(hits.map(\.recording) == reversed)
        #expect(await index.lastWork == RecordingSearchIndex.Work(inspected: 2, scored: 2))
    }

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
