import Foundation
import Testing
@testable import MeetingRecorder

@MainActor
struct QueueJournalTests {
    @Test func removeOnlyObsoleteCheckpoints() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let id = UUID()
        let file = f.directory.appendingPathComponent("\(id.uuidString).checkpoint")
        let orphan = f.directory.appendingPathComponent("\(UUID().uuidString).checkpoint")
        let other = f.directory.appendingPathComponent("다른 작업.checkpoint")
        do {
            let store = try QueueJournal(directory: f.directory)
            try store.save([.init(id: id, source: f.first, minutes: false, isFolder: true,
                                  track: .full, engine: SpeakerEngine.ecapa.rawValue)])
            for url in [file, orphan, other] { try Data([1]).write(to: url) }
        }
        let restored = TranscriptionQueue { $0.source }
        restored.setSavingRecording(true)
        await restored.restorePending(in: [f.root], directory: f.directory)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        restored.removeWaiting(id)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RestoreQueue-\(UUID().uuidString)", isDirectory: true)
        var first: URL { root.appendingPathComponent("first", isDirectory: true) }
        var second: URL { root.appendingPathComponent("second", isDirectory: true) }
        var directory: URL { root.appendingPathComponent("jobs", isDirectory: true) }
        var snapshot: URL { directory.appendingPathComponent("pending.json") }

        init() throws {
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func restoredJobsWaitForPowerAndMinutesRequireFreshConsent() async throws {
        let f = try Fixture()
        defer { f.remove() }
        do {
            let queue = TranscriptionQueue { $0.source }
            queue.setSavingRecording(true)
            await queue.restorePending(in: [f.root], directory: f.directory)
            let minutes = MeetingMinutesRequest(title: "PrivateTitle", provider: .codex,
                                                model: "PrivateModel", extraRequest: "PrivatePrompt")
            queue.enqueue([.init(source: f.first, track: .system, speakerEngine: .community1, maxSpeakers: 3),
                           .init(source: f.first, minutes: minutes), .init(source: f.second)])
            let data = try String(contentsOf: f.snapshot, encoding: .utf8)
            #expect(!data.contains("Private"))
            #expect(queue.prepareForQuit())
        }
        var calls: [URL] = []
        let restored = TranscriptionQueue {
            calls.append($0.source)
            return $0.source
        }
        restored.limitedStartupMemory = { true }
        restored.setSavingRecording(true)
        restored.setResourceHolds(recording: false, battery: true, memory: true)
        await restored.restorePending(in: [f.root], directory: f.directory)
        #expect(restored.persistenceError == nil)
        #expect(restored.hold == .saving)
        restored.setSavingRecording(false)
        #expect(restored.hold == .memory)
        restored.setResourceHolds(recording: false, battery: true, memory: false)
        #expect(restored.hold == .battery)
        #expect(restored.waitingCount == 2)
        #expect(restored.items.first?.request.track == .system)
        #expect(restored.items.first?.request.speakerEngine == .community1)
        #expect(restored.items.first?.request.maxSpeakers == 3)
        #expect(restored.reviews.map(\.source) == [f.first])
        restored.setResourceHolds(recording: false, battery: false, memory: false)
        #expect(restored.hold == .memory)
        #expect(calls.isEmpty)
        restored.limitedStartupMemory = { false }
        restored.setResourceHolds(recording: false, battery: false, memory: false)
        try await waitUntil { !restored.isProcessing }
        #expect(calls == [f.first, f.second])
        #expect(restored.reviews.count == 1)
        let review = try #require(restored.reviews.first)
        restored.removeReview(review.id)
        #expect(!FileManager.default.fileExists(atPath: f.snapshot.path))
    }

    @Test func interruptedQueueResumesActiveAndWaitingButNotCompletedJobs() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let third = f.root.appendingPathComponent("third", isDirectory: true)
        try FileManager.default.createDirectory(at: third, withIntermediateDirectories: false)
        do {
            let queue = TranscriptionQueue { request in
                if request.source == f.second { try await Task.sleep(for: .seconds(60)) }
                return request.source
            }
            await queue.restorePending(in: [f.root], directory: f.directory)
            queue.enqueue([.init(source: f.first), .init(source: f.second), .init(source: third)])
            try await waitUntil { queue.current?.source == f.second }
            #expect(queue.prepareForQuit())
            try await waitUntil { !queue.isProcessing }
            #expect(queue.completedCount == 1)
            #expect(queue.waitingCount == 2)
            #expect(queue.failedCount == 0)
        }
        let restored = TranscriptionQueue { $0.source }
        restored.setSavingRecording(true)
        await restored.restorePending(in: [f.root], directory: f.directory)
        #expect(restored.items.map(\.source) == [f.second, third])
        restored.removeWaiting(try #require(restored.items.first?.id))
        #expect(restored.items.map(\.source) == [third])
        restored.removeAllWaiting()
        #expect(!FileManager.default.fileExists(atPath: f.snapshot.path))
    }

    @Test func committedDocumentSkipsStaleQueueAfterCrashBeforeCleanup() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let id = UUID()
        do {
            let journal = try QueueJournal(directory: f.directory)
            let job = QueueEntry(id: id, source: f.second, minutes: false, isFolder: true,
                                 destination: f.first, library: f.root, track: .full, engine: "ecapa")
            try journal.save([job])
            let document = TranscriptDocument(title: "완료된 전사", segments: [])
            try QueueReceipt.$current.withValue(id) {
                _ = try MeetingDocuments.saveTranscript(document, in: f.first)
            }
            #expect(QueueReceipt.exists(for: id, in: f.first))
        }
        let queue = TranscriptionQueue { $0.source }
        queue.setSavingRecording(true)
        await queue.restorePending(in: [f.root], directory: f.directory)
        #expect(queue.persistenceError == nil)
        #expect(queue.items.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.snapshot.path))
    }

    @Test func secondInstanceCannotConsumeOrOverwriteQueue() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let first = TranscriptionQueue { $0.source }
        first.setSavingRecording(true)
        await first.restorePending(in: [f.root], directory: f.directory)
        first.enqueue([.init(source: f.first)])
        let snapshot = try Data(contentsOf: f.snapshot)
        let second = TranscriptionQueue { $0.source }
        await second.restorePending(in: [f.root], directory: f.directory)
        #expect(!second.acceptsWork)
        #expect(second.persistenceError != nil)
        #expect(second.enqueue([.init(source: f.second)]) == 0)
        #expect(try Data(contentsOf: f.snapshot) == snapshot)
        #expect(first.waitingCount == 1)
    }

    @Test func comparisonsReserveWorkerAndCancelOnQuit() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let queue = TranscriptionQueue { $0.source }
        queue.canReadFolder = { $0 != f.first }
        #expect(!queue.beginComparison(in: [f.first, f.second]))
        queue.canReadFolder = nil
        #expect(queue.beginComparison(in: [f.first, f.second]))
        #expect(queue.comparisonFolders == [f.first, f.second])
        #expect(!queue.beginComparison())
        queue.enqueue([.init(source: f.first)])
        #expect(queue.waitingCount == 1)
        #expect(queue.current == nil)
        queue.endComparison()
        #expect(queue.comparisonFolders.isEmpty)
        try await waitUntil { queue.completedCount == 1 }
        #expect(queue.beginComparison())
        var cancelled = false
        queue.cancelComparison = { cancelled = true }
        #expect(queue.prepareForQuit())
        #expect(cancelled)
        queue.endComparison()
        #expect(!queue.isProcessing)
        #expect(!queue.beginComparison())
    }
}
