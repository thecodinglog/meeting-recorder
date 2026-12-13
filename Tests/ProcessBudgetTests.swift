import Foundation
import Darwin
import Testing
@testable import MeetingRecorder

struct ProcessBudgetTests {
    @Test func rejectsExcessiveMemoryAndSustainedCPU() throws {
        let budget = ProcessBudget()
        let now = mach_absolute_time()
        #expect(ProcessBudget.memoryLimit <= ProcessInfo.processInfo.physicalMemory / 4)
        #expect(ProcessBudget.memoryLimit <= 3 * 1024 * 1024 * 1024)
        #expect(throws: RecordingError.self) {
            try budget.check(memory: ProcessBudget.memoryLimit + 1, cpu: 0, now: now)
        }
        try budget.check(memory: 1024, cpu: 1, now: now)
        #expect(throws: RecordingError.self) {
            try budget.check(memory: 1024, cpu: 150_000_000_000, now: now + 60_000_000_000)
        }
    }

    @Test func limitsWorkerThreadsAndShortLivedOutput() async throws {
        #expect(Transcriber.whisperThreads == 1)
        let result = try await LocalCommand.run(executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: [], environment: ["OPENBLAS_NUM_THREADS": "8"])
        #expect(result.text.contains("OPENBLAS_NUM_THREADS=1"))
        #expect(result.text.contains("OMP_NUM_THREADS=1"))
        await #expect(throws: RecordingError.self) {
            try await LocalCommand.run(executable: URL(fileURLWithPath: "/bin/dd"),
                arguments: ["if=/dev/zero", "bs=1048576", "count=9"], environment: [:])
        }
    }
}
