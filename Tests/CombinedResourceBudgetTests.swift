import Darwin
import Foundation
import Testing
@testable import MeetingRecorder

struct CombinedResourceBudgetTests {
    @Test func diskWaitCountsTowardFileProcessingPace() {
        #expect(FileProcessingPace.delay(elapsed: 20_000_000, cpu: 20_000_000) == 20_000_000)
        #expect(FileProcessingPace.delay(elapsed: 20_000_000, cpu: 15_000_000) == 10_000_000)
        #expect(FileProcessingPace.delay(elapsed: 120_000_000, cpu: 10_000_000) == 0)
        #expect(FileProcessingPace.delay(elapsed: 90_000_000, cpu: 90_000_000) == 20_000_000)
    }

    @Test func mixPacesParallelEncodersOnlyAboveOneCore() {
        let elapsed: UInt64 = 20_000_000
        #expect(FileProcessingPace.delay(elapsed: elapsed, cpu: 8_000_000, work: .mix) == 0)
        #expect(FileProcessingPace.delay(elapsed: elapsed, cpu: elapsed, work: .mix) == 0)
        #expect(FileProcessingPace.delay(elapsed: elapsed, cpu: 30_800_000, work: .mix) == 10_800_000)
        #expect(FileProcessingPace.delay(elapsed: elapsed, cpu: 60_000_000, work: .mix) == 20_000_000)
    }

    private func snapshot(_ time: UInt64, app: UInt64 = 0, first: UInt64 = 0, helper: UInt64 = 0,
                          second: UInt64 = 0, memory: [UInt64] = [1, 1, 1, 1]) -> ProcessSnapshot {
        func sample(_ cpu: UInt64, _ i: Int) -> ResourceSample {
            .init(time: time, cpu: cpu, memory: memory[i], started: 2)
        }
        return .init(app: sample(app, 0), workers: [
            101: [101: sample(first, 1), 102: sample(helper, 2)],
            202: [202: sample(second, 3)]
        ])
    }

    @Test func instantLimitCombinesHostDirectCommandsAndHelpers() {
        var budget = CombinedResourceBudget()
        let part = ProcessBudget.memoryLimit / 4
        let base = snapshot(100, memory: [part, part, part, part])
        #expect(budget.observe(base) == nil)
        let excess = snapshot(101, memory: [part, part, part, part + 10])
        #expect(excess.memory(of: 101) == part * 2)
        #expect(budget.observe(excess) == .memory(101))
        let onlyApp = ProcessSnapshot(app: ResourceSample(time: 102, cpu: 20, memory: ProcessBudget.memoryLimit + 1),
                                      workers: [:])
        #expect(budget.observe(onlyApp) == nil)
    }

    @Test func cpuCountsOnlyTheWindowAndSelectsMostExpensiveCommand() {
        var budget = CombinedResourceBudget()
        let start: UInt64 = 9_000
        let window = ProcessBudget.window
        let host = window * 100
        let before = snapshot(start, app: host)
        #expect(budget.observe(before) == nil)
        let half = snapshot(start + window / 2, app: host + window / 10, first: window / 4,
                            helper: window / 4, second: window / 4)
        #expect(budget.observe(half) == nil)
        let after = snapshot(start + window, app: host + window / 5, first: window / 2,
                             helper: window / 2, second: window / 2)
        #expect(abs(after.percentage(since: before) - 170) < 0.01)
        #expect(budget.observe(after) == .cpu(101))
        let quiet = snapshot(start + 2 * window, app: host + window / 5, first: window / 2,
                             helper: window / 2, second: window / 2)
        #expect(budget.observe(quiet) == nil)
    }

    @Test func cpuBoundaryAndReusedProcessIdentifier() {
        let window = ProcessBudget.window
        var budget = CombinedResourceBudget()
        let before = snapshot(10, first: 900, second: 500)
        #expect(budget.observe(before) == nil)
        let after = snapshot(10 + window, first: window + 900, second: window / 2 + 500)
        #expect(budget.observe(after) == nil)
        let changed = ProcessSnapshot(app: after.app, workers: [
            101: [101: .init(time: after.app.time, cpu: 50, memory: 2, started: 15)]
        ])
        #expect(changed.cpu(of: 101, since: before) == 50)
        #expect(changed.cpu(of: 202, since: before) == 0)
    }

    @Test func realHelperIsAttributedOnlyToItsLaunchingCommand() async throws {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/sh")
        command.arguments = ["-c", "/bin/sleep 4 & wait"]
        try command.run()
        defer { ProcessBudget.stop(command) }
        let pid = command.processIdentifier
        let registry = RunningCommands()
        let idle = await registry.snapshot()
        #expect(idle?.workers.isEmpty == true)
        for _ in 0..<60 {
            _ = try registry.check(pid)
            if let reading = await registry.snapshot(), let family = reading.workers[pid], family.count >= 2 {
                #expect(reading.workers.count == 1)
                #expect(family[getpid()] == nil)
                #expect(reading.memory(of: pid) > (family[pid]?.memory ?? 0))
                registry.remove(pid)
                #expect(await registry.snapshot()?.workers.isEmpty == true)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("외부 작업에 연결된 하위 프로세스를 측정하지 못했습니다.")
    }

    @Test func cancelledLocalTaskStopsPromptly() async throws {
        let job = Task {
            try await LocalCommand.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                       arguments: ["6"], environment: [:], timeout: 9)
        }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(ContinuousClock.now - started < .seconds(3))
    }
}
