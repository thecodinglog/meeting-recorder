import Foundation
import Testing
@testable import MeetingRecorder

@MainActor
private final class ControlledTranscriber {
    var requests: [TranscriptionQueue.Request] = []
    private var completions: [CheckedContinuation<URL, Error>] = []
    private(set) var maximumConcurrent = 0

    func process(_ request: TranscriptionQueue.Request) async throws -> URL {
        requests.append(request)
        return try await withCheckedThrowingContinuation { continuation in
            completions.append(continuation)
            maximumConcurrent = max(maximumConcurrent, completions.count)
        }
    }

    func finish(_ result: Result<URL, Error>) throws {
        try #require(!completions.isEmpty)
        completions.removeFirst().resume(with: result)
    }
}

@MainActor
struct TranscriptionQueueTests {
    private func source(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/queue-tests/\(name).wav") }
    private func request(_ name: String) -> TranscriptionQueue.Request { .init(source: source(name)) }
    private func output(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/queue-tests/\(name) 전사.txt") }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), "큐가 예상 상태에 도달하지 않았습니다.")
    }

    @Test func batchesAndAdditionsRunInOrderWithoutConcurrentWorkOrDuplicates() async throws {
        let runner = ControlledTranscriber()
        let queue = TranscriptionQueue(process: runner.process)
        var finished: [URL] = []
        var drains = 0
        queue.onFinish = { finished.append($0.source) }
        queue.onDrain = { drains += 1 }

        #expect(queue.enqueue([request("a"), request("b"), request("a")]) == 2)
        #expect(queue.pendingCount == 2)
        try await waitUntil { runner.requests.count == 1 }
        #expect(queue.current?.source == request("a").source)
        #expect(queue.enqueue([request("a"), request("b"), request("c")]) == 1)
        #expect(queue.waitingCount == 2)
        try runner.finish(.success(output("a")))
        try await waitUntil { runner.requests.count == 2 }
        try runner.finish(.success(output("b")))
        try await waitUntil { runner.requests.count == 3 }
        try runner.finish(.success(output("c")))
        try await waitUntil { drains == 1 }

        #expect(runner.requests.map(\.source) == [request("a").source, request("b").source, request("c").source])
        #expect(finished == runner.requests.map(\.source))
        #expect(runner.maximumConcurrent == 1)
        #expect(queue.completedCount == 3)
        #expect(queue.pendingCount == 0)
        #expect(queue.current == nil)

        // 큐가 비워진 뒤 같은 파일을 다시 요청해도 실행된다.
        #expect(queue.enqueue([request("a")]) == 1)
        try await waitUntil { runner.requests.count == 4 }
        try runner.finish(.success(output("a")))
        try await waitUntil { drains == 2 }
    }

    @Test func waitsForRecordingSaveBeforeStartingNextJob() async throws {
        let runner = ControlledTranscriber()
        let queue = TranscriptionQueue(process: runner.process)
        var drains = 0
        queue.onDrain = { drains += 1 }
        queue.enqueue([request("a"), request("b")])
        try await waitUntil { runner.requests.count == 1 }
        queue.setSavingRecording(true)
        try runner.finish(.success(output("a")))
        try await waitUntil { !queue.isProcessing }
        queue.enqueue([request("c")])
        #expect(!queue.isProcessing)
        #expect(queue.waitingCount == 2)
        #expect(drains == 0)
        queue.setSavingRecording(false)
        try await waitUntil { runner.requests.count == 2 }
        try runner.finish(.success(output("b")))
        try await waitUntil { runner.requests.count == 3 }
        try runner.finish(.success(output("c")))
        try await waitUntil { drains == 1 }
        #expect(runner.maximumConcurrent == 1)
    }

    @Test func failureKeepsDiagnosticsContinuesAndRetriesAtEndWithOriginalSettings() async throws {
        let runner = ControlledTranscriber()
        let queue = TranscriptionQueue(process: runner.process)
        let first = TranscriptionQueue.Request(source: source("a"), speakerEngine: .community1, maxSpeakers: 5)
        queue.enqueue([first, request("b"), request("c")])
        let id = try #require(queue.items.first?.id)
        let diagnostics = URL(fileURLWithPath: "/tmp/queue-diagnostics")
        try await waitUntil { runner.requests.count == 1 }
        try runner.finish(.failure(TranscriptionDiagnostics.Failure(stage: "음성 추출", detail: "테스트 실패",
                                                                   diagnostics: diagnostics, preservationError: nil)))
        try await waitUntil { runner.requests.count == 2 }
        let failed = try #require(queue.items.first { $0.id == id })
        #expect(failed.status == .failed)
        #expect(failed.error?.contains("테스트 실패") == true)
        #expect(failed.diagnostics == diagnostics)
        queue.retry(id)
        queue.retry(id)
        #expect(queue.items.count == 3)
        #expect(queue.items.last?.id == id)
        #expect(queue.items.last?.error == nil)
        try runner.finish(.success(output("b")))
        try await waitUntil { runner.requests.count == 3 }
        try runner.finish(.success(output("c")))
        try await waitUntil { runner.requests.count == 4 }
        let retried = try #require(runner.requests.last)
        #expect(retried.source == first.source)
        #expect(retried.speakerEngine == .community1)
        #expect(retried.maxSpeakers == 5)
        try runner.finish(.success(output("a")))
        try await waitUntil { queue.pendingCount == 0 }
        #expect(queue.completedCount == 3)
        #expect(queue.failedCount == 0)
        #expect(queue.items.last?.output == output("a"))
    }

    @Test func removingWaitingAndFinishedRowsPreservesRunningWork() async throws {
        let runner = ControlledTranscriber()
        let queue = TranscriptionQueue(process: runner.process)
        queue.enqueue([request("a"), request("b"), request("c")])
        let firstID = queue.items[0].id
        let lastID = queue.items[2].id
        try await waitUntil { runner.requests.count == 1 }
        queue.removeWaiting(firstID)
        #expect(queue.items.count == 3)
        try runner.finish(.success(output("a")))
        try await waitUntil { runner.requests.count == 2 }
        queue.clearFinished()
        queue.removeWaiting(lastID)
        #expect(queue.items.count == 1)
        #expect(queue.current?.source == request("b").source)
        try runner.finish(.success(output("b")))
        try await waitUntil { queue.pendingCount == 0 }
        #expect(runner.requests.count == 2)
        #expect(queue.items.first?.output == output("b"))
    }

    @Test func aliasesAreDeduplicatedAndEmptyBatchesStayIdle() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("QueueTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let alias = root.appendingPathComponent("alias")
        let folder = root.appendingPathComponent("recording")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let runner = ControlledTranscriber()
        let queue = TranscriptionQueue(process: runner.process)
        #expect(queue.enqueue([]) == 0)
        #expect(queue.pendingCount == 0)
        #expect(queue.enqueue([.init(source: alias), .init(source: folder)]) == 1)
        try await waitUntil { runner.requests.count == 1 }
        #expect(runner.requests[0].isFolder)
        try runner.finish(.success(output("folder")))
        try await waitUntil { queue.pendingCount == 0 }
    }

    @Test func minutesDependOnTheQueuedTranscriptionAndRetryBothAfterFailure() async throws {
        let runner = ControlledTranscriber()
        let queue = TranscriptionQueue(process: runner.process)
        let transcript = request("a")
        let minutes = TranscriptionQueue.Request(source: transcript.source, minutes:
            .init(title: "회의 A", provider: .claude, model: "chosen", extraRequest: "결정사항"))
        #expect(queue.enqueue([transcript, minutes, minutes, request("b")]) == 3)
        let minutesID = queue.items[1].id
        try await waitUntil { runner.requests.count == 1 }
        try runner.finish(.failure(RecordingError.invalid("전사 오류")))
        try await waitUntil { runner.requests.count == 2 }
        #expect(queue.items[1].status == .failed)
        #expect(queue.items[1].error?.contains("선행 전사") == true)
        queue.retry(minutesID)
        try runner.finish(.success(output("b")))
        try await waitUntil { runner.requests.count == 3 }
        try runner.finish(.success(output("a")))
        try await waitUntil { runner.requests.count == 4 }
        #expect(runner.requests.map(\.kind) == [.transcription, .transcription, .transcription, .minutes])
        #expect(runner.requests.last?.minutes?.model == "chosen")
        try runner.finish(.success(output("minutes")))
        try await waitUntil { !queue.isProcessing }
        #expect(queue.items.last?.status == .completed)
    }

    @Test func cancellingWaitingTranscriptionSkipsItsMinutes() async throws {
        let runner = ControlledTranscriber()
        let queue = TranscriptionQueue(process: runner.process)
        let minutes = TranscriptionQueue.Request(source: source("b"), minutes:
            .init(title: "회의 B", provider: .codex, model: "", extraRequest: ""))
        queue.enqueue([request("a"), request("b"), minutes])
        queue.removeWaiting(queue.items[1].id)
        #expect(queue.items.last?.status == .failed)
        try await waitUntil { runner.requests.count == 1 }
        try runner.finish(.success(output("a")))
        try await waitUntil { !queue.isProcessing }
        #expect(runner.requests.count == 1)
    }

    @Test func captureFolderAndTracksAreExcludedWhileOtherMinutesAndTranscriptionsRun() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RecordingWork-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = ControlledTranscriber()
        let queue = TranscriptionQueue(process: runner.process)
        let recorder = Recorder(baseFolder: root, queue: queue, monitorMeetings: false)
        try await waitUntil { recorder.canAddTranscriptions }
        let live = root.appendingPathComponent("live", isDirectory: true)
        let saved = root.appendingPathComponent("saved", isDirectory: true)
        for folder in [live, saved] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        recorder.previewRecordingState()
        #expect(recorder.isRecording)
        #expect(recorder.canAddTranscriptions)
        recorder.library.activeRecordingFolder = live.resolvingSymlinksInPath().standardizedFileURL
        let item = SavedRecording(folder: saved, title: "저장된 회의", audio: saved.appendingPathComponent("전체.m4a"),
                                  createdAt: Date(), mainOffset: 0, transcriptOutdated: false)
        recorder.transcribe([live, live.appendingPathComponent("시스템.m4a")])
        #expect(queue.items.isEmpty)
        recorder.generateMinutes([item])
        #expect(queue.items.isEmpty)
        #expect(recorder.message?.contains("미리보기") == true)
        recorder.notes.privacy.enabled = false
        recorder.generateMinutes([item], track: .system, maxSpeakers: 3)
        recorder.generateMinutes([item])
        try #require(queue.items.map(\.request.kind) == [.transcription, .minutes])
        #expect(queue.items[0].request.maxSpeakers == 3)
        #expect(queue.items[0].request.track == .system)
        #expect(recorder.hasPendingWork(in: saved))
        try await waitUntil { runner.requests.count == 1 }
        try runner.finish(.success(saved.appendingPathComponent(MeetingDocuments.transcriptName)))
        try await waitUntil { runner.requests.count == 2 }
        try runner.finish(.success(saved.appendingPathComponent(MeetingDocuments.minutesName)))
        try await waitUntil { !queue.isProcessing }
        #expect(!recorder.hasPendingWork(in: saved))
    }

    @Test func unrelatedFolderFailsWithoutCreatingAnEmptyTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("QueueFolder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = TranscriptionQueue()
        queue.enqueue([.init(source: root)])
        try await waitUntil { queue.pendingCount == 0 }
        #expect(queue.failedCount == 1)
        #expect(queue.items.first?.error?.contains("녹음 폴더") == true)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(Transcriber.transcriptName).path))
    }
}

extension TranscriptionQueueTests {
    @Test func cancelRunningTranscriptionSkipsDependentAndContinues() async throws {
        let first = request("취소")
        let next = request("계속")
        let minutes = TranscriptionQueue.Request(source: first.source, minutes:
            .init(title: "선행 취소", provider: .codex, model: "", extraRequest: ""))
        let queue = TranscriptionQueue { request in
            if request.source == first.source {
                try await Task.sleep(for: .seconds(10))
            }
            return request.source
        }
        queue.enqueue([first, minutes, next])
        try await waitUntil { queue.current?.source == first.source }
        queue.cancelCurrent(queue.items[0].id)
        try await waitUntil { !queue.isProcessing }
        #expect(queue.items[0].error?.contains("취소") == true)
        #expect(queue.items[1].status == .failed)
        #expect(queue.items[2].status == .completed)
    }
}
