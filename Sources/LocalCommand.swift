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
                    timeout: TimeInterval = 180) async throws -> LocalCommandResult {
        let command = LocalCommand()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await Task.detached(priority: .utility) {
                try command.execute(executable: executable, arguments: arguments, input: input,
                                    environment: environment, timeout: timeout)
            }.value
        } onCancel: { command.cancel() }
    }

    private func execute(executable: URL, arguments: [String], input: String,
                         environment: [String: String], timeout: TimeInterval) throws -> LocalCommandResult {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("MeetingRecorder-LLM-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let stdinURL = folder.appendingPathComponent("input.txt")
        let stdoutURL = folder.appendingPathComponent("output.txt")
        let stderrURL = folder.appendingPathComponent("error.txt")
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
        child.environment = environment
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = stderr
        child.qualityOfService = .utility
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
        let deadline = Date().addingTimeInterval(timeout)
        while child.isRunning {
            lock.lock(); let stopped = cancelled; lock.unlock()
            if stopped { throw CancellationError() }
            if Date() > deadline { throw RecordingError.invalid("AI 응답 시간이 초과되었습니다. 연결 상태를 확인하고 다시 시도해 주세요.") }
            for url in [stdoutURL, stderrURL] {
                if (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 > 8 * 1024 * 1024 {
                    throw RecordingError.invalid("AI 응답이 너무 커서 중단했습니다.")
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        child.waitUntilExit()
        lock.lock(); let stopped = cancelled; lock.unlock()
        if stopped { throw CancellationError() }
        return try LocalCommandResult(status: child.terminationStatus, stdout: Data(contentsOf: stdoutURL), stderr: Data(contentsOf: stderrURL))
    }
}
