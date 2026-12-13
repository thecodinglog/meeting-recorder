import Foundation
import Darwin

struct MeetingModelOption: Identifiable, Equatable {
    let id: String
    let title: String
}

enum MeetingModels {
    static let claude: [MeetingModelOption] = [
        .init(id: "sonnet", title: "Sonnet"), .init(id: "opus", title: "Opus"), .init(id: "haiku", title: "Haiku")
    ]

    static func parsePage(_ result: [String: Any]) -> [MeetingModelOption] {
        var seen = Set<String>()
        return (result["data"] as? [[String: Any]] ?? []).compactMap { model in
            guard model["hidden"] as? Bool != true,
                  let id = (model["id"] ?? model["model"]) as? String, !id.isEmpty,
                  seen.insert(id).inserted else { return nil }
            return MeetingModelOption(id: id, title: model["displayName"] as? String ?? id)
        }
    }

    /// 공식 app-server에서 카탈로그만 조회한다. 대화나 추론 작업을 생성하지 않는다.
    static func codex(executable: URL) async throws -> [MeetingModelOption] {
        try await Task.detached(priority: .utility) { try fetch(executable: executable) }.value
    }

    private static func fetch(executable: URL) throws -> [MeetingModelOption] {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("MeetingRecorder-Models-\(UUID().uuidString)")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let outputURL = folder.appendingPathComponent("output.jsonl")
        try Data().write(to: outputURL)
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        let input = Pipe()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["app-server", "-c", "model_provider=\"openai\"", "-c", "features.plugins=false",
                             "-c", "features.apps=false", "-c", "features.hooks=false", "-c", "notify=[]"]
        process.environment = ProcessBudget.environment(MeetingLLM.environment(executable: executable))
        process.currentDirectoryURL = folder
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .background
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
                Thread.sleep(forTimeInterval: 0.1)
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
        }
        func send(_ message: [String: Any]) throws {
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: message) + Data([10]))
        }
        try send(["id": 0, "method": "initialize", "params": ["clientInfo": ["name": "meeting_recorder", "title": "Meeting Recorder", "version": "1.0"]]])
        var handled = 0, expectedID = 0
        var models: [MeetingModelOption] = []
        var budget = ProcessBudget()
        var lastSize: UInt64 = 0
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, process.isRunning {
            try budget.check(process)
            let size = try output.offset()
            guard size != lastSize else { Thread.sleep(forTimeInterval: 0.1); continue }
            guard size < 4 * 1024 * 1024 else { throw RecordingError.invalid("모델 목록이 너무 큽니다.") }
            lastSize = size
            let bytes = try Data(contentsOf: outputURL)
            guard bytes.count < 4 * 1024 * 1024 else { throw RecordingError.invalid("모델 목록이 너무 큽니다.") }
            let lines = bytes.split(separator: 10, omittingEmptySubsequences: false).dropLast()
            for line in lines.dropFirst(handled) {
                handled += 1
                guard let message = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      message["id"] as? Int == expectedID else { continue }
                guard message["error"] == nil, let result = message["result"] as? [String: Any] else {
                    throw RecordingError.invalid("Codex 모델 목록을 읽지 못했습니다.")
                }
                if expectedID == 0 {
                    try send(["method": "initialized"])
                } else {
                    for model in parsePage(result) where !models.contains(where: { $0.id == model.id }) { models.append(model) }
                    if result["nextCursor"] as? String == nil { return models }
                }
                expectedID += 1
                guard expectedID < 20 else { throw RecordingError.invalid("모델 목록 페이지가 너무 많습니다.") }
                var params: [String: Any] = ["limit": 100, "includeHidden": false]
                if let cursor = result["nextCursor"] as? String { params["cursor"] = cursor }
                try send(["id": expectedID, "method": "model/list", "params": params])
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw RecordingError.invalid("모델 목록을 불러오지 못했습니다. 다시 확인해 주세요.")
    }
}
