import Foundation
import Testing
@testable import MeetingRecorder

struct TranscriptionDiagnosticsTests {
    @Test func speechDetectionUsesOriginalTimeAndSkipsOnlySilence() throws {
        let speech = try #require(VoiceActivity("""
        Detected 2 speech segments:
        Speech segment 0: start = 0.00, end = 563.00
        Speech segment 1: start = 710.00, end = 829.00
        """))
        #expect(speech.ranges == [0..<5.63, 7.1..<8.29])
        #expect(speech.overlaps(start: 5.62, end: 6))
        #expect(!speech.overlaps(start: 5.63, end: 7.1))
        #expect(speech.overlaps(start: 6.8, end: 7.2))
        #expect(!speech.overlaps(start: 8.29, end: 10))
        #expect(!speech.overlaps(start: 7.2, end: 7.2))
        #expect(VoiceActivity("\nDetected 0 speech segments:\n\n")?.ranges.isEmpty == true)
    }

    @Test func failedSpeechDetectionCannotEraseATranscript() {
        for text in ["", "Detected 1 speech segments:",
                     "Detected 1 speech segments:\nSpeech segment 0: start = 10, end = 0",
                     "Detected 1 speech segments:\nSpeech segment 0: start = 0, end = inf",
                     "Detected 1 speech segments:\nSpeech segment 1: start = 1, end = 2",
                     "Detected 2 speech segments:\nSpeech segment 0: start = 9, end = 11\nSpeech segment 1: start = 1, end = 4"] {
            #expect(VoiceActivity(text) == nil)
        }
    }

    @Test func validWhisperResultsKeepTimesAndText() throws {
        let data = Data(#"{"transcription":[{"offsets":{"from":1250,"to":2800},"text":" 안녕하세요 "}]}"#.utf8)
        let result = try Transcriber.decodeWhisper(data, speaker: "나")
        #expect(result.count == 1)
        #expect(result[0].start == 1.25)
        #expect(result[0].end == 2.8)
        #expect(result[0].speaker == "나")
        #expect(result[0].text == "안녕하세요")
        #expect(try Transcriber.decodeWhisper(Data(#"{"transcription":[]}"#.utf8), speaker: "나").isEmpty)
    }

    @Test func decodingErrorsIdentifyTheField() throws {
        let data = Data(#"{"transcription":[{"offsets":{"from":"oops","to":2800},"text":"test"}]}"#.utf8)
        do {
            _ = try Transcriber.decodeWhisper(data, speaker: "나")
            Issue.record("자료형 오류를 감지하지 못했습니다")
        } catch {
            let detail = TranscriptionDiagnostics.describe(error)
            #expect(detail.contains("$.transcription[0].offsets.from"))
            #expect(detail.contains("JSON 자료형 오류"))
        }
    }

    @Test func failurePreservesExactResultAndLogWithoutAudio() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let diagnostic = try TranscriptionDiagnostics(source: URL(fileURLWithPath: "/example/recording"),
            temporaryRoot: root, archiveRoot: root.appendingPathComponent("logs"))
        diagnostic.stage = "음성 인식 결과 읽기 (나.json)"
        let invalid = Data([0x7b, 0xff, 0x7d])
        try invalid.write(to: diagnostic.work.appendingPathComponent("나.json"))
        try Data("engine log".utf8).write(to: diagnostic.work.appendingPathComponent("나.log"))
        try Data([0, 1]).write(to: diagnostic.work.appendingPathComponent("나.wav"))
        do {
            _ = try Transcriber.decodeWhisper(invalid, speaker: "나")
            Issue.record("잘못된 JSON을 감지하지 못했습니다")
        } catch {
            let failure = diagnostic.preserve(error)
            #expect(failure.localizedDescription.contains(diagnostic.stage))
            #expect(failure.detail.contains("JSON 형식 오류"))
            #expect(failure.preservationError == nil)
            #expect(try Data(contentsOf: failure.diagnostics.appendingPathComponent("나.json")) == invalid)
            #expect(try String(contentsOf: failure.diagnostics.appendingPathComponent("나.log"), encoding: .utf8) == "engine log")
            #expect(FileManager.default.fileExists(atPath: failure.diagnostics.appendingPathComponent("failure.txt").path))
            #expect(!FileManager.default.fileExists(atPath: failure.diagnostics.appendingPathComponent("나.wav").path))
            #expect(!FileManager.default.fileExists(atPath: diagnostic.work.path))
        }
    }

    @Test func archiveFailureKeepsOriginalEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let diagnostic = try TranscriptionDiagnostics(source: root, temporaryRoot: root,
            archiveRoot: root.appendingPathComponent("not-a-directory"))
        try Data().write(to: diagnostic.archiveRoot)
        try Data("{}".utf8).write(to: diagnostic.work.appendingPathComponent("result.json"))
        let failure = diagnostic.preserve(NSError(domain: "test", code: 1))
        #expect(failure.preservationError != nil)
        #expect(failure.diagnostics == diagnostic.work)
        #expect(FileManager.default.fileExists(atPath: diagnostic.work.appendingPathComponent("result.json").path))
    }

    @Test func successRemovesTemporaryWorkspace() async throws {
        let work = try await TranscriptionDiagnostics.run(source: URL(fileURLWithPath: "/example")) { diagnostic in
            try Data("{}".utf8).write(to: diagnostic.work.appendingPathComponent("result.json"))
            return diagnostic.work
        }
        #expect(!FileManager.default.fileExists(atPath: work.path))
    }
}
