import Foundation
import Darwin

struct LocalCommandResult {
    let status: Int32
    let stdout: Data
    let stderr: Data
    var text: String { String(decoding: stdout, as: UTF8.self) }
}

/// 셸을 거치지 않고 실행한다. 파일 기반 입출력으로 긴 전사의 파이프 교착을 피한다.
final class LocalCommand: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        if let running, running.isRunning { running.terminate() }
    }

    static func run(executable: URL, arguments: [String], input: String = "", environment: [String: String],
                    timeout: TimeInterval = 180, errorLog: URL? = nil) async throws -> LocalCommandResult {
        let command = LocalCommand()
        let tracker = ResourceUsageTracker.current
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached(priority: .utility) {
                try ResourceUsageTracker.$current.withValue(tracker) {
                    try command.execute(executable: executable, arguments: arguments, input: input,
                                        environment: environment, timeout: timeout, errorLog: errorLog)
                }
            }.value
        } onCancel: { command.cancel() }
    }

    /// 백업과 검증은 녹음 교체 전까지 순서대로 끝내야 한다.
    static func runBackup(_ executable: String, arguments: [String]) throws -> Int32 {
        try LocalCommand().execute(executable: URL(fileURLWithPath: executable), arguments: arguments,
                                   input: "", environment: ProcessInfo.processInfo.environment,
                                   timeout: 6 * 3600, errorLog: nil).status
    }

    private func execute(executable: URL, arguments: [String], input: String,
                         environment: [String: String], timeout: TimeInterval, errorLog: URL?) throws -> LocalCommandResult {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("MeetingRecorder-LLM-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let stdinURL = folder.appendingPathComponent("input.txt")
        let stdoutURL = folder.appendingPathComponent("output.txt")
        let stderrURL = errorLog ?? folder.appendingPathComponent("error.txt")
        try Data(input.utf8).write(to: stdinURL)
        try Data().write(to: stdoutURL)
        try Data().write(to: stderrURL)
        let stdin = try FileHandle(forReadingFrom: stdinURL)
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stdin.close(); try? stdout.close(); try? stderr.close() }
        let child = Process()
        child.executableURL = executable
        child.arguments = arguments
        child.currentDirectoryURL = folder
        child.environment = ProcessBudget.environment(environment)
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = stderr
        child.qualityOfService = .background
        let exited = DispatchSemaphore(value: 0)
        child.terminationHandler = { _ in exited.signal() }
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        process = child
        do { try child.run() } catch { lock.unlock(); throw error }
        lock.unlock()
        defer {
            if child.isRunning {
                child.terminate()
                Thread.sleep(forTimeInterval: 0.2)
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                child.waitUntilExit()
            }
            lock.lock(); process = nil; lock.unlock()
        }
        let deadline = DispatchTime.now() + timeout
        var budget = ProcessBudget()
        func checkOutput() throws {
            if try stdout.offset() > 8 * 1_024 * 1_024 || stderr.offset() > 8 * 1_024 * 1_024 {
                throw RecordingError.invalid("프로그램 출력이 너무 커서 작업을 중단했습니다.")
            }
        }
        while child.isRunning {
            lock.lock(); let stopped = cancelled; lock.unlock()
            if stopped { throw CancellationError() }
            if DispatchTime.now() >= deadline { throw RecordingError.invalid("작업 시간이 초과되었습니다. 다시 시도해 주세요.") }
            try budget.check(child)
            try checkOutput()
            if exited.wait(timeout: min(deadline, .now() + .milliseconds(250))) == .success { break }
        }
        child.waitUntilExit()
        lock.lock(); let stopped = cancelled; lock.unlock()
        if stopped { throw CancellationError() }
        try checkOutput()
        return try LocalCommandResult(status: child.terminationStatus, stdout: Data(contentsOf: stdoutURL), stderr: Data(contentsOf: stderrURL))
    }
}
