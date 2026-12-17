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

    /// Foundation은 스레드별 실행 목록에 해제된 Process의 주소를 남긴다. 새 작업이 그 주소를 다시 쓰고 다른
    /// 스레드에서 실행되면, 예전 스레드의 waitUntilExit()는 오지 않을 종료 알림을 끝없이 기다린다.
    @Test func stopReturnsWhenProcessAddressIsReusedAcrossThreads() throws {
        func make(_ path: String, _ arguments: [String] = []) -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            return process
        }
        func address(_ process: Process) -> UInt { UInt(bitPattern: Unmanaged.passUnretained(process).toOpaque()) }
        let old = SerialThread(), other = SerialThread()
        defer { old.finish(); other.finish() }
        for _ in 0..<5 {
            var stale = Set<UInt>()
            #expect(old.run {
                var finished = [Process]()
                for _ in 0..<16 {
                    let process = make("/usr/bin/true")
                    guard (try? process.run()) != nil else { continue }
                    process.waitUntilExit()
                    finished.append(process)
                }
                stale = Set(finished.map(address))
            })
            // 같은 주소가 나올 때까지 만들고, 쓰지 않은 작업은 잡아 두어 주소가 겹치지 않게 한다.
            var candidates = [Process]()
            for _ in 0..<64 {
                candidates.append(make("/bin/sleep", ["5"]))
                if stale.contains(address(candidates[candidates.count - 1])) { break }
            }
            let process = candidates[candidates.count - 1]
            #expect(other.run { try? process.run() })
            try #require(process.processIdentifier > 0)
            let stopped = old.run { ProcessBudget.stop(process) }
            #expect(stopped, "종료된 작업을 계속 기다리고 있습니다.")
            #expect(!process.isRunning)
            guard stopped else { return }
            #expect(process.terminationReason == .uncaughtSignal)
            #expect(process.terminationStatus == SIGTERM)
        }
    }

    @Test func stopKillsCommandThatIgnoresTermination() async throws {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap '' TERM; echo ready; while :; do /bin/sleep 0.05; done"]
        process.standardOutput = output
        try process.run()
        #expect(try output.fileHandleForReading.read(upToCount: 6) == Data("ready\n".utf8))
        let started = ContinuousClock.now
        ProcessBudget.stop(process)
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(!process.isRunning)
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGKILL)
    }
}

/// 지정한 스레드에서 작업을 차례로 실행하고, 제한 시간 안에 끝났는지 알려 준다.
private final class SerialThread: @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private var work: (() -> Void)?

    init() {
        Thread.detachNewThread { [self] in
            while true {
                ready.wait()
                guard let work else { return }
                autoreleasepool { work() }
            }
        }
    }

    func run(_ body: @escaping () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        work = { body(); done.signal() }
        ready.signal()
        return done.wait(timeout: .now() + 8) == .success
    }

    func finish() {
        work = nil
        ready.signal()
    }
}
