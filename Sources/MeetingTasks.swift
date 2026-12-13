import Foundation
import CryptoKit
import EventKit

/// 전사 원본의 시각을 그대로 보관한다. 재생할 때 편집된 전체 파일의 시작 시각을 뺀다.
struct MeetingTask: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let owner: String
    let deadline: String
    let due: Date?
    let seconds: Double?

    init(title: String, owner: String, deadline: String, source: String) {
        self.title = title
        self.owner = owner.isEmpty ? "미정" : owner
        self.deadline = deadline.isEmpty ? "미정" : deadline
        self.due = Self.date(deadline)
        let seconds = TranscriptPlayback.firstTimestamp(source)
        self.seconds = seconds
        // 같은 표 안에서 행이 바뀌어도 완료 상태가 해당 작업을 따라간다.
        let identity = [title, self.owner, self.deadline, String(Int(seconds ?? -1))].joined(separator: "\u{1f}")
        id = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func belongs(to name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return owner.components(separatedBy: CharacterSet(charactersIn: ",;/·")).contains { person in
            let person = person.prefix { $0 != "(" }.trimmingCharacters(in: .whitespacesAndNewlines)
            return person == "나" || (!name.isEmpty && person.localizedCaseInsensitiveCompare(name) == .orderedSame)
        }
    }

    private static let datePattern = try! NSRegularExpression(pattern: #"^([0-9]{4})[-./년]\s*([0-9]{1,2})[-./월]\s*([0-9]{1,2})[.일]?$"#)

    private static func triple(_ pattern: NSRegularExpression, _ text: String) -> (Int, Int, Int)? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern.firstMatch(in: text, range: range) else { return nil }
        func part(_ i: Int) -> Int { Int((text as NSString).substring(with: match.range(at: i))) ?? 0 }
        return (part(1), part(2), part(3))
    }

    private static func date(_ text: String) -> Date? {
        // ‘다음 주’·‘금요일’ 등 기준일이 불확실한 값은 원문만 표시한다.
        guard let (y, m, d) = triple(datePattern, text) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        let parts = DateComponents(year: y, month: m, day: d)
        return parts.isValidDate(in: calendar) ? calendar.date(from: parts) : nil
    }
}

/// 회의록 생성 시 요청하는 Markdown 표를 읽는다. 이전 형식의 회의록도 같은 열 이름이면 처리한다.
struct MeetingSummary: Sendable {
    private(set) var decisions: [String] = []
    private(set) var tasks: [MeetingTask] = []

    init(_ markdown: String = "") {
        var inDecisions = false
        var columns: (title: Int, owner: Int, due: Int, source: Int?)?
        var seen = Set<String>()
        let decoration = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "*_~\u{60}"))
        let numbering = CharacterSet(charactersIn: "# 0123456789.-):*")
        for line in markdown.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.contains("|") {
                inDecisions = false
                let columnsText = text.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                let fields = columnsText.split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: decoration) }
                if let columns {
                    guard fields.indices.contains(max(columns.title, columns.owner, columns.due)),
                          !fields[columns.title].isEmpty,
                          !fields[columns.title].allSatisfy({ "-: ".contains($0) }),
                          !["없음", "해당 없음", "미정", "작업", "-"].contains(fields[columns.title]) else { continue }
                    let source = columns.source.flatMap { fields.indices.contains($0) ? fields[$0] : nil } ?? ""
                    let action = MeetingTask(title: fields[columns.title], owner: fields[columns.owner],
                                             deadline: fields[columns.due], source: source)
                    if seen.insert(action.id).inserted { tasks.append(action) }
                } else {
                    let labels = fields.map { $0.replacingOccurrences(of: " ", with: "") }
                    if let title = labels.firstIndex(where: { ["작업", "할일", "후속할일", "업무", "조치사항"].contains($0) }),
                       let owner = labels.firstIndex(where: { $0.hasPrefix("담당") }),
                       let due = labels.firstIndex(where: { $0.hasPrefix("기한") || $0.hasPrefix("마감") }) {
                        columns = (title, owner, due, labels.firstIndex(where: { $0.contains("근거") || $0.contains("시각") }))
                    }
                }
                continue
            }
            columns = nil
            let header = text.trimmingCharacters(in: numbering).replacingOccurrences(of: " ", with: "")
            if header.hasPrefix("결정사항") || header == "결정" || header == "주요결정" {
                inDecisions = true
            } else if text.hasPrefix("#") || header.hasPrefix("후속할일") || header == "확인이필요한내용" {
                inDecisions = false
            } else if inDecisions {
                let decision = text.trimmingCharacters(in: CharacterSet(charactersIn: "-*• \t"))
                if !decision.isEmpty && decision != "없음" { decisions.append(decision) }
            }
        }
    }
}

struct MeetingTaskState: Codable, Sendable {
    private static let file = ".meeting-task-state.json"
    var completed = Set<String>()
    var exported = Set<String>()

    static func load(in folder: URL) throws -> Self {
        let url = folder.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: RecordingInfo.readMetadata(url))
    }

    func save(in folder: URL) throws {
        let data = try JSONEncoder().encode(self)
        guard data.count <= 1_024 * 1_024 else { throw RecordingError.invalid("할 일 상태 파일이 너무 큽니다.") }
        try data.write(to: folder.appendingPathComponent(Self.file), options: .atomic)
    }
}

@MainActor
enum MeetingTaskReminders {
    static func add(_ task: MeetingTask, recording: SavedRecording) async throws {
        let store = EKEventStore()
        guard try await store.requestFullAccessToReminders() else {
            throw RecordingError.invalid("시스템 설정의 개인정보 보호 및 보안에서 미리 알림 접근을 허용하세요.")
        }
        guard let list = store.defaultCalendarForNewReminders() else {
            throw RecordingError.invalid("미리 알림 앱에서 기본 목록을 설정하세요.")
        }
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list
        reminder.title = task.title
        var notes = [recording.title, "담당자 · \(task.owner)", "기한 · \(task.deadline)"]
        if let seconds = task.seconds { notes.append("원음 · \(RecordingLibrary.time(seconds))") }
        reminder.notes = notes.joined(separator: "\n")
        if let due = task.due {
            let calendar = Calendar(identifier: .gregorian)
            reminder.dueDateComponents = calendar.dateComponents([.calendar, .year, .month, .day], from: due)
        }
        try store.save(reminder, commit: true)
    }
}
