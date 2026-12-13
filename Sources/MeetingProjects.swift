import Foundation

/// 폴더 안에 분류를 기록해 이름을 바꾸거나 저장 위치를 옮겨도 유지한다.
struct MeetingProject: Codable, Equatable, Sendable {
    private static let file = ".meeting-project.json"
    let name: String

    static func load(in folder: URL) throws -> String {
        let file = folder.appendingPathComponent(Self.file)
        guard FileManager.default.fileExists(atPath: file.path) else { return "" }
        return try JSONDecoder().decode(Self.self, from: RecordingInfo.readMetadata(file)).name
    }

    static func assign(_ name: String, in folder: URL) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= 80 else { throw RecordingError.invalid("프로젝트 이름은 80자까지 입력하세요.") }
        let file = folder.appendingPathComponent(Self.file)
        let data = try JSONEncoder().encode(Self(name: name))
        try data.write(to: file, options: .atomic)
    }
}

struct MeetingManagementEntry: Identifiable, Sendable {
    var id: URL { recording.folder }
    let recording: SavedRecording
    var project = ""
    var summary = MeetingSummary()
    var state = MeetingTaskState()
    var issue: String?

    /// 이 화면을 열거나 목록이 변경됐을 때만 순차 조회한다. 문서 원문은 한 번에 한 건만 읽는다.
    static func load(_ items: [SavedRecording], minutes: Set<URL>) async throws -> [Self] {
        var result: [Self] = []
        for item in items {
            try Task.checkCancellation()
            let entry = autoreleasepool { () -> Self in
                var value = Self(recording: item)
                do {
                    value.project = try MeetingProject.load(in: item.folder)
                    if minutes.contains(item.folder), !item.transcriptOutdated {
                        let url = item.folder.appendingPathComponent(MeetingDocuments.minutesName)
                        let data = try RecordingInfo.readMetadata(url)
                        guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                        value.summary = MeetingSummary(text)
                        if !value.summary.tasks.isEmpty { value.state = try MeetingTaskState.load(in: item.folder) }
                    }
                } catch {
                    value.issue = error.localizedDescription
                }
                return value
            }
            result.append(entry)
        }
        return result
    }
}
