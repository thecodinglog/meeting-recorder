import Foundation

struct RecordingSearchHit: Sendable, Equatable {
    let recording: SavedRecording
    let source: String
}

/// 목록과 개별 발화에 같은 띄어쓰기·오타 허용 기준을 적용한다.
struct RecordingTextQuery {
    private let phrase: String
    private let terms: [SearchTerm]
    private let timeQuery: Bool
    var isEmpty: Bool { terms.isEmpty }

    init(_ query: String) {
        let words = SearchField.words(in: query)
        phrase = words.joined()
        terms = Set(words).map(SearchTerm.init)
        timeQuery = query.contains(":") &&
            words.allSatisfy { $0 == "오전" || $0 == "오후" || $0.allSatisfy(\.isNumber) }
    }

    func matches(_ text: String) throws -> Bool {
        try autoreleasepool { try score(SearchField(text)) != nil }
    }

    fileprivate func score(_ field: SearchField) throws -> Int? {
        try field.score(phrase: phrase, terms: terms, exactPhrase: timeQuery)
    }
}

/// 목록과 문서가 바뀐 경우에만 파일 상태를 확인하고, 변경된 문서만 다시 색인한다.
actor RecordingSearchIndex {
    struct Changes: Sendable {
        let since: UUID
        let folders: Set<URL>
    }

    struct Work: Equatable, Sendable {
        var inspected = 0
        var scored = 0
    }

    private struct FileStamp: Equatable {
        let url: URL
        let modified: Date?
        let size: Int?
        let identifier: UInt64?

        init?(_ url: URL) {
            guard let values = try? FileManager.default.attributesOfItem(atPath: url.path),
                  values[.type] as? FileAttributeType == .typeRegular else { return nil }
            self.url = url
            modified = values[.modificationDate] as? Date
            size = values[.size] as? Int
            identifier = values[.systemFileNumber] as? UInt64
        }
    }

    private struct Document {
        let stamp: FileStamp
        let field: SearchField

        static func load(_ stamp: FileStamp?, previous: Self?) -> Self? {
            guard let stamp else { return nil }
            if previous?.stamp == stamp { return previous }
            if (stamp.size ?? 0) > 512 * 1_024 {
                return Self(stamp: stamp, field: SearchField(largeDocument: stamp.url))
            }
            guard let data = try? RecordingInfo.readMetadata(stamp.url),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return Self(stamp: stamp, field: SearchField(text))
        }

        static func memo(_ stamp: FileStamp?, previous: Self?) -> Self? {
            guard let stamp else { return nil }
            if previous?.stamp == stamp { return previous }
            guard let memo = try? MeetingMemo.load(in: stamp.url.deletingLastPathComponent()), !memo.isEmpty else { return nil }
            return Self(stamp: stamp, field: SearchField(memo.searchText))
        }
    }

    private struct Entry {
        let recording: SavedRecording
        let name: SearchField
        let transcript: Document?
        let minutes: Document?
        let memo: Document?
        var needsRefresh = false
        var documentBytes: Int {
            let documents = (transcript?.stamp.size ?? 0) + (minutes?.stamp.size ?? 0)
            return documents + (memo?.stamp.size ?? 0)
        }

        var indexBytes: Int {
            let documents = (transcript?.field.estimatedBytes ?? 0) + (minutes?.field.estimatedBytes ?? 0)
            return documents + (memo?.field.estimatedBytes ?? 0) + name.estimatedBytes
        }

        init(_ item: SavedRecording, previous: Self?) throws {
            recording = item
            if let previous, previous.recording == item {
                name = previous.name
            } else {
                let date = Calendar(identifier: .gregorian).dateComponents(in: .current, from: item.createdAt)
                let year = date.year ?? 0, month = date.month ?? 0, day = date.day ?? 0
                let iso = String(format: "%04d-%02d-%02d", year, month, day)
                let hour = date.hour ?? 0, minute = date.minute ?? 0
                let time = String(format: "%02d:%02d", hour, minute)
                let localHour = hour % 12 == 0 ? 12 : hour % 12
                let localTime = "\(hour < 12 ? "오전" : "오후") " + String(format: "%d:%02d", localHour, minute)
                name = SearchField([item.title, item.folder.lastPathComponent, item.audio.lastPathComponent,
                                    "\(iso) \(time)", "\(iso) \(localTime)", "\(month)월 \(day)일"].joined(separator: " "))
            }
            func stamp(_ fileName: String) -> FileStamp? {
                FileStamp(item.folder.appendingPathComponent(fileName))
            }
            transcript = Document.load(stamp(MeetingDocuments.transcriptName) ?? stamp(MeetingDocuments.legacyTranscriptName),
                                       previous: previous?.transcript)
            try Task.checkCancellation()
            minutes = Document.load(stamp(MeetingDocuments.minutesName), previous: previous?.minutes)
            try Task.checkCancellation()
            memo = Document.memo(stamp(MeetingMemo.fileName), previous: previous?.memo)
        }
    }

    // 본문 색인에서 빠진 큰 문서도 같은 검색어의 점수만 있으면 다시 열 필요가 없다.
    private struct Score {
        let recording: SavedRecording
        let value: Int
        let source: String
    }
    static let scoreLimit = 2_048
    private var scoredQuery: String?
    private var scores: [URL: Score] = [:]
    var cachedScoreCount: Int { scores.count }
    private(set) var lastWork = Work()
    private var entries: [URL: Entry] = [:]
    private var lastRevision: UUID?
    private let cacheLimit: Int
    private(set) var cachedBytes = 0
    private(set) var cachedIndexBytes = 0
    private let indexLimit = 8 * 1_024 * 1_024

    init(cacheLimit: Int = 4 * 1_024 * 1_024) {
        self.cacheLimit = max(0, cacheLimit)
    }

    func releaseMemory() {
        entries.removeAll()
        scores.removeAll()
        scoredQuery = nil
        lastRevision = nil
        cachedBytes = 0
        cachedIndexBytes = 0
        lastWork = Work()
    }

    private func advance(to revision: UUID, recordings: [SavedRecording], changes: Changes?) throws {
        guard lastRevision != revision else { return }
        if let changes, changes.since == lastRevision {
            // 전사·메모 갱신은 변경한 폴더의 점수만 버리고 다음 검색에서 해당 파일 상태를 확인한다.
            for folder in changes.folders {
                entries[folder]?.needsRefresh = true
                scores[folder] = nil
            }
        } else {
            // 검색이 취소됐거나 전체 목록을 다시 읽었다면 기준 버전부터 다시 맞춘다.
            if !entries.isEmpty {
                var retained = Set<URL>()
                for item in recordings where entries[item.folder] != nil { retained.insert(item.folder) }
                try Task.checkCancellation()
                entries = entries.filter { retained.contains($0.key) }
                for folder in retained { entries[folder]?.needsRefresh = true }
                cachedBytes = entries.values.reduce(0) { $0 + $1.documentBytes }
                cachedIndexBytes = entries.values.reduce(0) { $0 + $1.indexBytes }
            }
            scores.removeAll()
        }
        lastRevision = revision
    }

    func search(_ query: String, in recordings: [SavedRecording], revision: UUID,
                changes: Changes? = nil) throws -> [RecordingSearchHit] {
        try Task.checkCancellation()
        let matcher = RecordingTextQuery(query)
        var work = Work()
        defer { lastWork = work }
        if matcher.isEmpty {
            return query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? recordings.map { RecordingSearchHit(recording: $0, source: "") } : []
        }
        if scoredQuery != query {
            scores.removeAll(keepingCapacity: true)
            scoredQuery = query.utf8.count <= 4_096 ? query : nil
        }
        try advance(to: revision, recordings: recordings, changes: changes)
        var results: [(score: Int, order: Int, hit: RecordingSearchHit)] = []
        for (order, recording) in recordings.enumerated() {
            try Task.checkCancellation()
            if let score = scores[recording.folder], score.recording == recording {
                if score.value > 0 {
                    results.append((score.value, order, RecordingSearchHit(recording: recording, source: score.source)))
                }
                continue
            }
            work.scored += 1
            let previous = entries[recording.folder]
            let entry: Entry
            if let previous, !previous.needsRefresh, previous.recording == recording {
                entry = previous
            } else {
                work.inspected += 1
                entry = try autoreleasepool { try Entry(recording, previous: previous) }
                if let removed = entries.removeValue(forKey: recording.folder) {
                    cachedBytes -= removed.documentBytes
                    cachedIndexBytes -= removed.indexBytes
                }
                // 최신 문서부터 보관하고 한도를 넘는 항목은 이번 검색에서만 사용한다.
                if entries.count < 512, entry.documentBytes <= cacheLimit - cachedBytes,
                   entry.indexBytes <= indexLimit - cachedIndexBytes {
                    entries[recording.folder] = entry
                    cachedBytes += entry.documentBytes
                    cachedIndexBytes += entry.indexBytes
                }
            }
            var best = 0
            var source = ""
            for (field, label, bonus) in [(Optional(entry.name), "녹음 이름·날짜", 2),
                                          (entry.memo?.field, "메모·태그", 1),
                                          (entry.minutes?.field, "회의록", 1),
                                          (entry.transcript?.field, "전사", 0)] {
                guard best < 100 + bonus, let field,
                      let score = try matcher.score(field) else { continue }
                if score + bonus > best {
                    best = score + bonus
                    source = label
                }
            }
            if scoredQuery != nil, scores.count < Self.scoreLimit || scores[recording.folder] != nil {
                scores[recording.folder] = Score(recording: recording, value: best, source: source)
            }
            if best > 0 {
                results.append((best, order, RecordingSearchHit(recording: recording, source: source)))
            }
        }
        try Task.checkCancellation()
        return results.sorted {
            $0.score == $1.score ? $0.order < $1.order : $0.score > $1.score
        }.map(\.hit)
    }
}

private struct SearchTerm {
    let text: String
    let scalars: [Unicode.Scalar]
    let tolerance: Int

    init(_ word: String) {
        text = word
        scalars = Array(word.unicodeScalars)
        // 날짜와 시각의 숫자는 정확하게 일치시킨다.
        if scalars.count < 3 || scalars.count > 64 || scalars.allSatisfy(CharacterSet.decimalDigits.contains) {
            tolerance = 0
        } else {
            tolerance = scalars.count >= 7 ? 2 : 1
        }
    }

    /// 허용 거리 안쪽의 대각선만 계산하는 Levenshtein 거리.
    func matches(_ word: String, previous: inout [Int], current: inout [Int]) -> Bool {
        let n = scalars.count
        for column in 0...min(n, tolerance + 1) { previous[column] = column }
        for (offset, scalar) in word.unicodeScalars.enumerated() {
            let row = offset + 1
            let lower = max(1, row - tolerance)
            let upper = min(n, row + tolerance)
            current[lower - 1] = lower == 1 ? row : tolerance + 1
            var smallest = current[lower - 1]
            for column in lower...upper {
                let cost = scalar == scalars[column - 1] ? 0 : 1
                current[column] = min(current[column - 1] + 1, previous[column] + 1, previous[column - 1] + cost)
                smallest = min(smallest, current[column])
            }
            if smallest > tolerance { return false }
            if upper < n { current[upper + 1] = tolerance + 1 }
            swap(&current, &previous)
        }
        return previous[n] <= tolerance
    }
}

private struct SearchField {
    let compact: String
    let wordsByLength: [Int: [String]]
    private let largeDocument: URL?

    // 원문과 별도로 보관하는 정규화 문자열, 단어 배열과 길이별 묶음을 예산에 반영한다.
    var estimatedBytes: Int {
        let wordCount = wordsByLength.values.reduce(0) { $0 + $1.count }
        return compact.utf8.count * 2 + wordCount * 48 + wordsByLength.count * 64
    }

    init(_ text: String) {
        largeDocument = nil
        let words = Self.words(in: text)
        compact = words.joined()
        wordsByLength = Dictionary(grouping: Set(words), by: { $0.unicodeScalars.count })
    }

    init(largeDocument: URL) {
        self.largeDocument = largeDocument
        compact = ""
        wordsByLength = [:]
    }

    static func words(in text: String) -> [String] {
        normalizedDates(in: text)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "ko_KR"))
            .precomposedStringWithCanonicalMapping.unicodeScalars
            .split(whereSeparator: { !CharacterSet.alphanumerics.contains($0) })
            .map(String.init)
    }

    // 연·월·일을 한 단어로 색인해 녹음 시각의 숫자가 날짜와 섞이지 않게 한다.
    private static let datePattern = try! NSRegularExpression(pattern:
        #"(?<![0-9])([0-9]{4})(?:[ \t]*[-./년][ \t]*|[ \t]+)([0-9]{1,2})(?:[ \t]*[-./월][ \t]*|[ \t]+)([0-9]{1,2})(?![0-9])(?:일)?"#)

    private static func normalizedDates(in text: String) -> String {
        let input = text as NSString
        let matches = datePattern.matches(in: text, range: NSRange(location: 0, length: input.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for match in matches {
            let month = Int(input.substring(with: match.range(at: 2))) ?? 0
            let day = Int(input.substring(with: match.range(at: 3))) ?? 0
            guard (1...12).contains(month), (1...31).contains(day) else { continue }
            result += input.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += " " + input.substring(with: match.range(at: 1)) + String(format: "%02d%02d ", month, day)
            cursor = NSMaxRange(match.range)
        }
        return result + input.substring(from: cursor)
    }

    func score(phrase: String, terms: [SearchTerm], exactPhrase: Bool) throws -> Int? {
        if let largeDocument {
            return try Self.scan(largeDocument, phrase: phrase, terms: terms, exactPhrase: exactPhrase)
        }
        if compact.range(of: phrase, options: .literal) != nil { return 100 }
        if exactPhrase { return nil }
        var fuzzyMatches = 0
        for term in terms {
            if terms.count > 1, compact.range(of: term.text, options: .literal) != nil { continue }
            guard term.tolerance > 0 else { return nil }
            let length = term.scalars.count
            var previous = Array(repeating: 0, count: length + 1)
            var current = previous
            var matched = false
            for candidateLength in (length - term.tolerance)...(length + term.tolerance) {
                guard let words = wordsByLength[candidateLength] else { continue }
                for (index, word) in words.enumerated() {
                    if index.isMultiple(of: 256) { try Task.checkCancellation() }
                    if term.matches(word, previous: &previous, current: &current) { matched = true; break }
                }
                if matched { break }
            }
            guard matched else { return nil }
            fuzzyMatches += 1
        }
        return fuzzyMatches == 0 ? 85 : 70 - 10 * fuzzyMatches / terms.count
    }

    // 긴 문서의 색인은 한 블록씩 버린다. 경계의 한글과 날짜는 다음 블록에서도 확인한다.
    private static func scan(_ url: URL, phrase: String, terms: [SearchTerm], exactPhrase: Bool) throws -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var overlap = Data()
        var found = Set<String>()
        var fuzzy = Set<String>()
        while let block = try handle.read(upToCount: 128 * 1_024), !block.isEmpty {
            try Task.checkCancellation()
            overlap.append(block)
            let field = autoreleasepool { SearchField(String(decoding: overlap, as: UTF8.self)) }
            if field.compact.range(of: phrase, options: .literal) != nil { return 100 }
            overlap = Data(overlap.suffix(4_096))
            if exactPhrase { continue }
            for term in terms where !found.contains(term.text) {
                if field.compact.range(of: term.text, options: .literal) != nil {
                    found.insert(term.text)
                    fuzzy.remove(term.text)
                } else if !fuzzy.contains(term.text),
                          try field.score(phrase: term.text, terms: [term], exactPhrase: false) != nil {
                    fuzzy.insert(term.text)
                }
            }
        }
        guard found.count + fuzzy.count == terms.count else { return nil }
        return fuzzy.isEmpty ? 85 : 70 - 10 * fuzzy.count / terms.count
    }
}
