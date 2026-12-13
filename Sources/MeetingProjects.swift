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
    private var hasMinutes = false
    private var minutesStamp: MinutesStamp?

    private struct MinutesStamp: Equatable, Sendable {
        let modified: Date
        let size: Int
        let fileNumber: UInt64

        init?(_ url: URL) {
            guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
                  values[.type] as? FileAttributeType == .typeRegular,
                  let modified = values[.modificationDate] as? Date,
                  let size = values[.size] as? Int,
                  let fileNumber = values[.systemFileNumber] as? UInt64 else { return nil }
            self.modified = modified
            self.size = size
            self.fileNumber = fileNumber
        }
    }

    /// 화면에 표시한 행만 재사용한다. 전체 새로고침 때도 같은 파일은 분석 결과를 유지한다.
    static func load(_ items: [SavedRecording], minutes: Set<URL>, reusing previous: [Self] = [],
                     changedFolders: Set<URL>? = nil,
                     parse: (String) -> MeetingSummary = MeetingSummary.init) async throws -> [Self] {
        let existing = Dictionary(previous.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [Self] = []
        result.reserveCapacity(items.count)
        for item in items {
            try Task.checkCancellation()
            let prior = existing[item.folder]
            let hasMinutes = minutes.contains(item.folder) && !item.transcriptOutdated
            if let prior, changedFolders?.contains(item.folder) == false, prior.recording == item,
               hasMinutes == prior.hasMinutes {
                result.append(prior)
                continue
            }
            let entry = autoreleasepool { () -> Self in
                var value = Self(recording: item)
                value.hasMinutes = hasMinutes
                do {
                    value.project = try MeetingProject.load(in: item.folder)
                    if hasMinutes {
                        let url = item.folder.appendingPathComponent(MeetingDocuments.minutesName)
                        let stamp = MinutesStamp(url)
                        if let prior, let stamp, stamp == prior.minutesStamp {
                            value.summary = prior.summary
                        } else {
                            let data = try RecordingInfo.readMetadata(url)
                            guard let text = String(data: data, encoding: .utf8) else {
                                throw CocoaError(.fileReadInapplicableStringEncoding)
                            }
                            value.summary = parse(text)
                        }
                        value.minutesStamp = stamp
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
