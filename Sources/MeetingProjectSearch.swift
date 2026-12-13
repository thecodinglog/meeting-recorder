import Foundation

/// 검색을 실행한 순간의 프로젝트와 현재 문서만 확인한다. 결과에는 일치한 줄의 일부만 보관한다.
struct MeetingProjectSearch: Sendable {
    enum Scope: String, CaseIterable, Sendable {
        case all = "전체"
        case decisions = "결정 사항"
        case tasks = "할 일"
        case memo = "메모·태그"
        case minutes = "회의록"
        case transcript = "전사"
    }

    struct Excerpt: Sendable {
        let before: String
        let match: String
        let after: String
        let seconds: Double?
    }

    struct Hit: Identifiable, Sendable {
        let id: URL
        let row: Int
        let source: String
        let file: URL?
        let excerpt: Excerpt
        var task: MeetingTask?
    }

    static let resultLimit = 100
    static let queryByteLimit = 512
    private(set) var hits = [Hit]()
    private(set) var skippedFiles = 0

    static func search(_ query: String, scope: Scope, project: String?, entries: [MeetingManagementEntry],
                       transcripts: [URL: URL], minutes: Set<URL>) async throws -> Self {
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = Self()
        guard !phrase.isEmpty, phrase.utf8.count <= queryByteLimit else { return result }
        for (row, entry) in entries.enumerated() {
            try Task.checkCancellation()
            guard project == nil || entry.project == project else { continue }
            let hit = try autoreleasepool { () throws -> Hit? in
                func hit(_ source: String, _ excerpt: Excerpt, file: URL? = nil, task: MeetingTask? = nil) -> Hit {
                    Hit(id: entry.id, row: row, source: source, file: file, excerpt: excerpt, task: task)
                }
                let current = !entry.recording.transcriptOutdated
                let markdown = entry.id.appendingPathComponent(MeetingDocuments.minutesName)
                if current, minutes.contains(entry.id) {
                    if scope == .all || scope == .decisions {
                        for text in entry.summary.decisions {
                            try Task.checkCancellation()
                            if let match = excerpt(phrase, in: text) {
                                return hit(Scope.decisions.rawValue, match, file: markdown)
                            }
                        }
                    }
                    if scope == .all || scope == .tasks {
                        for task in entry.summary.tasks {
                            try Task.checkCancellation()
                            let text = [task.title, task.owner, task.deadline].joined(separator: " · ")
                            if let match = excerpt(phrase, in: text) {
                                return hit(Scope.tasks.rawValue, match, file: markdown, task: task)
                            }
                        }
                    }
                }
                if scope == .all, let match = excerpt(phrase, in: entry.recording.title) {
                    return hit("녹음 제목", match)
                }
                if scope == .all || scope == .memo {
                    do {
                        let memo = try MeetingMemo.load(in: entry.id)
                        if let match = excerpt(phrase, in: memo.searchText) { return hit(Scope.memo.rawValue, match) }
                    } catch { result.skippedFiles += 1 }
                }
                guard current else { return nil }
                if scope == .all || scope == .minutes, minutes.contains(entry.id),
                   let match = try result.scan(phrase, in: markdown) {
                    return hit(Scope.minutes.rawValue, match, file: markdown)
                }
                if scope == .all || scope == .transcript, let file = transcripts[entry.id],
                   let match = try result.scan(phrase, in: file) {
                    return hit(Scope.transcript.rawValue, match, file: file)
                }
                return nil
            }
            if let hit {
                result.hits.append(hit)
                if result.hits.count == resultLimit { break }
            }
        }
        return result
    }

    private static func excerpt(_ phrase: String, in text: String) -> Excerpt? {
        guard let range = text.localizedStandardRange(of: phrase) else { return nil }
        let line = text.lineRange(for: range)
        let before = text[line.lowerBound..<range.lowerBound].suffix(54)
        let after = text[range.upperBound..<line.upperBound].prefix(92)
        return Excerpt(before: (before.startIndex > line.lowerBound ? "…" : "") + String(before),
                       match: String(text[range]),
                       after: after.trimmingCharacters(in: .newlines) + (after.endIndex < line.upperBound ? "…" : ""),
                       seconds: TranscriptPlayback.firstTimestamp(String(text[line])))
    }

    /// 블록 경계에 걸친 한글과 시각을 위해 직전 4 KiB를 겹쳐 읽는다.
    private mutating func scan(_ phrase: String, in file: URL) throws -> Excerpt? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  var remaining = attributes[.size] as? Int else { throw CocoaError(.fileReadUnknown) }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var buffer = Data()
            while remaining > 0 {
                try Task.checkCancellation()
                let match = try autoreleasepool { () throws -> Excerpt? in
                    guard let block = try handle.read(upToCount: min(remaining, 64 * 1_024)), !block.isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    remaining -= block.count
                    buffer.append(block)
                    let found = Self.excerpt(phrase, in: String(decoding: buffer, as: UTF8.self))
                    buffer = Data(buffer.suffix(4_096))
                    return found
                }
                if let match { return match }
            }
            return nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            skippedFiles += 1
            return nil
        }
    }
}
