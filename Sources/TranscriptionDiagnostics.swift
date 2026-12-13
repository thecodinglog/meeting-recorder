import Foundation

/// 성공한 작업은 지우고, 실패한 작업의 인식 결과와 로그만 로컬에 남긴다.
final class TranscriptionDiagnostics {
    struct Failure: LocalizedError {
        let stage: String
        let detail: String
        let diagnostics: URL
        let preservationError: String?

        var errorDescription: String? {
            var text = "\(stage): \(detail)\n진단 기록: \(diagnostics.path)"
            if let preservationError {
                text += "\n진단 폴더 저장 실패로 임시 작업을 보존했습니다: \(preservationError)"
            }
            return text
        }
    }

    let work: URL
    let source: URL
    let archiveRoot: URL
    var stage = "전사 준비"
    var warnings: [String] = []

    init(source: URL, temporaryRoot: URL = FileManager.default.temporaryDirectory,
         archiveRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MeetingRecorder/Transcription", isDirectory: true)) throws {
        self.source = source
        self.archiveRoot = archiveRoot
        work = temporaryRoot.appendingPathComponent("MeetingRecorder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
    }

    static func run<T>(source: URL, operation: (TranscriptionDiagnostics) async throws -> T) async throws -> T {
        let diagnostic = try TranscriptionDiagnostics(source: source)
        do {
            let result = try await operation(diagnostic)
            diagnostic.removeWork()
            return result
        } catch {
            if Task.isCancelled || error is CancellationError {
                diagnostic.removeWork()
                throw CancellationError()
            }
            throw diagnostic.preserve(error)
        }
    }

    func removeWork() { try? FileManager.default.removeItem(at: work) }

    func retainWarning(_ message: String) throws {
        let destination = archiveRoot.appendingPathComponent(work.lastPathComponent)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for file in try FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)
            where ["json", "log"].contains(file.pathExtension) {
            try archive(file, in: destination)
        }
        if !warnings.contains(message) { warnings.append(message) }
        try warnings.joined(separator: "\n").write(to: destination.appendingPathComponent("warning.txt"), atomically: true, encoding: .utf8)
    }

    func preserve(_ error: Error) -> Failure {
        let detail = Self.describe(error)
        let report = "원본: \(source.path)\n단계: \(stage)\n오류: \(detail)\n상세: \(String(reflecting: error))\n"
        let destination = archiveRoot.appendingPathComponent(work.lastPathComponent, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true,
                                                  attributes: [.posixPermissions: 0o700])
            for file in try FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil)
                where ["json", "log"].contains(file.pathExtension) {
                try archive(file, in: destination)
            }
            try report.write(to: destination.appendingPathComponent("failure.txt"), atomically: true, encoding: .utf8)
            removeWork()
            return Failure(stage: stage, detail: detail, diagnostics: destination, preservationError: nil)
        } catch {
            // 권한이나 여유 공간 문제로 보존에 실패해도 원래 진단 자료는 지우지 않는다.
            try? report.write(to: work.appendingPathComponent("failure.txt"), atomically: true, encoding: .utf8)
            return Failure(stage: stage, detail: detail, diagnostics: work,
                           preservationError: error.localizedDescription)
        }
    }

    private func archive(_ file: URL, in directory: URL) throws {
        let target = directory.appendingPathComponent(file.lastPathComponent)
        let staged = directory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        try FileManager.default.copyItem(at: file, to: staged)
        guard Darwin.rename(staged.path, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func describe(_ error: Error) -> String {
        func path(_ keys: [CodingKey]) -> String {
            keys.reduce("$") { result, key in
                if let index = key.intValue { return "\(result)[\(index)]" }
                return "\(result).\(key.stringValue)"
            }
        }
        switch error {
        case DecodingError.dataCorrupted(let context):
            let underlying = context.underlyingError.map { " / \(($0 as NSError).debugDescription)" } ?? ""
            return "JSON 형식 오류 (\(path(context.codingPath))): \(context.debugDescription)\(underlying)"
        case DecodingError.keyNotFound(let key, let context):
            return "JSON 필수 항목 누락: \(path(context.codingPath + [key]))"
        case DecodingError.typeMismatch(let type, let context):
            return "JSON 자료형 오류 (\(path(context.codingPath)), 필요한 형식: \(type): \(context.debugDescription)"
        case DecodingError.valueNotFound(let type, let context):
            return "JSON 값 누락 (\(path(context.codingPath)), 필요한 형식: \(type)"
        default:
            let nsError = error as NSError
            return "\(error.localizedDescription) [\(nsError.domain) \(nsError.code)]"
        }
    }
}
