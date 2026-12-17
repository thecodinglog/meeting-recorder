import Foundation
import Testing
@testable import MeetingRecorder

struct MeetingHistoryTests {
    private func folder() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try Data().write(to: path.appendingPathComponent("전체.m4a"))
        return path.resolvingSymlinksInPath().standardizedFileURL
    }

    private func metadata(_ n: Int) -> MeetingDocuments.MinutesMetadata {
        .init(fingerprint: "전사 \(n)", provider: "codex", model: "model-\(n)",
              createdAt: Date(timeIntervalSince1970: Double(n)), privacy: n == 1 ? .masked : .original)
    }

    @Test func restoreKeepsOriginalMetadataAndMakesTheReplacedVersionAvailable() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let recording = try RecordingStore.recording(in: root)
        let file = try MeetingMinutesHistory.save("첫 버전", metadata: metadata(1), in: root)
        _ = try MeetingMinutesHistory.save("둘째 버전", metadata: metadata(2), in: root)
        let first = try MeetingMinutesHistory.load(in: root)
        #expect(first.current?.text == "둘째 버전")
        #expect(first.previous.map(\.text) == ["첫 버전"])
        let old = try #require(first.previous.first)
        _ = try await first.restore(old.id, recording: recording)
        #expect(try String(contentsOf: file, encoding: .utf8) == "첫 버전")
        let restored = try MeetingMinutesHistory.load(in: root)
        #expect(restored.current?.metadata.fingerprint == metadata(1).fingerprint)
        #expect(restored.current?.metadata.model == "model-1")
        #expect(restored.current?.metadata.createdAt == metadata(1).createdAt)
        #expect(restored.current?.metadata.privacy == .masked)
        #expect(restored.previous.map(\.text) == ["둘째 버전"])
        #expect(restored.previous.first?.metadata.privacy == .original)
        #expect(try MeetingTransmissionLog.events(in: root).isEmpty)
        #expect(MeetingDocuments.derivedNames.contains(MeetingMinutesHistory.fileName))
        #expect(!MeetingDocuments.derivedNames.contains(MeetingTransmissionLog.fileName))
    }

    @Test func staleRestoreDoesNotReplaceANewerLocalEditOrLoseHistory() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let recording = try RecordingStore.recording(in: root)
        let file = root.appendingPathComponent(MeetingDocuments.minutesName)
        try "이전 앱의 회의록".write(to: file, atomically: true, encoding: .utf8)
        _ = try MeetingMinutesHistory.save("새 회의록", metadata: metadata(1), in: root)
        let snapshot = try MeetingMinutesHistory.load(in: root)
        let old = try #require(snapshot.previous.first)
        #expect(old.metadata.privacy == nil)
        try "외부 편집 중".write(to: file, atomically: true, encoding: .utf8)
        await #expect(throws: RecordingError.self) { try await snapshot.restore(old.id, recording: recording) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "외부 편집 중")
        #expect(try MeetingMinutesHistory.load(in: root).previous.first?.id == old.id)
    }

    @Test func historyIsBoundedAndRejectsDamagedArchiveWithoutReplacingMinutes() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        for n in 0...12 {
            _ = try MeetingMinutesHistory.save("\(n)", metadata: metadata(n), in: root)
        }
        let snapshot = try MeetingMinutesHistory.load(in: root)
        #expect(snapshot.previous.count == MeetingMinutesHistory.limit)
        #expect(snapshot.previous.first?.text == "11")
        #expect(snapshot.previous.last?.text == "2")
        let archive = root.appendingPathComponent(MeetingMinutesHistory.fileName)
        try Data("손상".utf8).write(to: archive)
        #expect(throws: (any Error).self) {
            try MeetingMinutesHistory.save("13", metadata: metadata(13), in: root)
        }
        let file = root.appendingPathComponent(MeetingDocuments.minutesName)
        #expect(try String(contentsOf: file, encoding: .utf8) == "12")
        #expect(try String(contentsOf: archive, encoding: .utf8) == "손상")
    }

    @Test func localComparisonMarksDuplicatedRemovedAndInsertedLines() async throws {
        let old = "회의\n결정\n결정\n종료"
        let current = "회의\n결정\n변경\n종료"
        let diff = try MeetingMinutesPreview.changes(from: old, to: current)
        #expect(diff.contains("− 3   결정"))
        #expect(diff.contains("+ 3   변경"))
        #expect(!diff.contains("종료"))
        let long = String(repeating: "길게\n", count: 6_000)
        let pages = try await MeetingMinutesPreview.pages(for: long, comparingWith: nil)
        #expect(pages.count > 1)
        #expect(pages.joined() == long)
    }

    @Test func logTracksEachPartAndFinalRequestWithoutPrivateContentOrQueueReceipt() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let text = String(repeating: "가", count: 13_000)
        let input = TranscriptDocument(title: "기밀제목", segments: [
            .init(start: 1, end: 2, speaker: "화자1", text: "기밀원문" + text),
            .init(start: 3, end: 4, speaker: "화자1", text: "기밀원문" + text)
        ])
        let payload = MeetingPayload(document: input, profiles: [.init(id: "화자1", name: "기밀이름")], request: "기밀지시")
        let log = MeetingTransmissionLog(folders: [root], provider: .codex, model: "model-a", privacy: .original)
        let job = UUID()
        try await QueueReceipt.$current.withValue(job) {
            _ = try await MeetingLLM.compose(payload: payload, log: log, progress: { _ in }) { _, _ in
                let event = try MeetingTransmissionLog.events(in: root).first
                #expect(event?.outcome == .pending)
                return "기밀응답"
            }
        }
        #expect(!QueueReceipt.exists(for: job, in: root))
        let events = try MeetingTransmissionLog.events(in: root)
        #expect(events.map(\.kind) == [.minutes, .partial, .partial])
        #expect(events.allSatisfy { $0.outcome == .received && $0.privacy == .original && $0.model == "model-a" })
        let raw = try String(contentsOf: root.appendingPathComponent(MeetingTransmissionLog.fileName), encoding: .utf8)
        #expect(!raw.contains("기밀"))
        #expect(!raw.contains("가가가"))
    }

    @Test func twoRecordingComparisonLogsOnlyStatusEvenOnFailureAndCancel() async throws {
        let a = try folder(), b = try folder()
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
        }
        let log = MeetingTransmissionLog(folders: [a, b], provider: .claude, model: "기밀 모델", privacy: .masked)
        await #expect(throws: RecordingError.self) {
            try await log.track(.comparison) { throw RecordingError.invalid("기밀 오류") }
        }
        await #expect(throws: CancellationError.self) {
            try await log.track(.comparison) { throw CancellationError() }
        }
        for root in [a, b] {
            let events = try MeetingTransmissionLog.events(in: root)
            #expect(events.map(\.outcome) == [.cancelled, .failed])
            #expect(events.allSatisfy { $0.kind == .comparison && $0.provider == .claude && $0.privacy == .masked })
            let raw = try String(contentsOf: root.appendingPathComponent(MeetingTransmissionLog.fileName), encoding: .utf8)
            #expect(!raw.contains("기밀"))
        }
    }

    @Test func unavailableAuditFileStopsRequestBeforeInvokingTheProvider() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("손상".utf8).write(to: root.appendingPathComponent(MeetingTransmissionLog.fileName))
        let log = MeetingTransmissionLog(folders: [root], provider: .codex, model: "", privacy: .reviewed)
        var invoked = false
        await #expect(throws: RecordingError.self) {
            try await log.track(.minutes) { invoked = true; return "응답" }
        }
        #expect(!invoked)
    }
}
