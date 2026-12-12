import Foundation

struct RecordingSearchHit: Sendable {
    let recording: SavedRecording
    let source: String
}

/// 목록과 문서가 바뀐 경우에만 파일 상태를 확인하고, 변경된 문서만 다시 색인한다.
actor RecordingSearchIndex {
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
            guard let text = try? String(contentsOf: stamp.url, encoding: .utf8) else { return nil }
            return Self(stamp: stamp, field: SearchField(text))
        }
    }

    private struct Entry {
        let recording: SavedRecording
        let name: SearchField
        let transcript: Document?
        let minutes: Document?
        let revision: UUID

        init(_ item: SavedRecording, previous: Self?, revision: UUID) {
            recording = item
            self.revision = revision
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
            minutes = Document.load(stamp(MeetingDocuments.minutesName), previous: previous?.minutes)
        }
    }

    private var entries: [URL: Entry] = [:]
    private var lastRevision: UUID?

    func search(_ query: String, in recordings: [SavedRecording], revision: UUID) throws -> [RecordingSearchHit] {
        let terms = SearchField.words(in: query)
        if terms.isEmpty {
            return query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? recordings.map { RecordingSearchHit(recording: $0, source: "") } : []
        }
        if lastRevision != revision {
            let folders = Set(recordings.map(\.folder))
            entries = entries.filter { folders.contains($0.key) }
            lastRevision = revision
        }
        let phrase = terms.joined()
        let uniqueTerms = Set(terms).map(SearchTerm.init)
        let timeQuery = query.contains(":") &&
            terms.allSatisfy { $0 == "오전" || $0 == "오후" || $0.allSatisfy(\.isNumber) }
        var results: [(score: Int, order: Int, hit: RecordingSearchHit)] = []
        for (order, recording) in recordings.enumerated() {
            try Task.checkCancellation()
            let previous = entries[recording.folder]
            let entry: Entry
            if let previous, previous.revision == revision, previous.recording == recording {
                entry = previous
            } else {
                entry = Entry(recording, previous: previous, revision: revision)
                entries[recording.folder] = entry
            }
            var best = 0
            var source = ""
            for (field, label, bonus) in [(Optional(entry.name), "녹음 이름·날짜", 2),
                                          (entry.transcript?.field, "전사", 0),
                                          (entry.minutes?.field, "회의록", 1)] {
                guard best < 100 + bonus, let field,
                      let score = try field.score(phrase: phrase, terms: uniqueTerms, exactPhrase: timeQuery) else { continue }
                if score + bonus > best {
                    best = score + bonus
                    source = label
                }
            }
            if best > 0 {
                results.append((best, order, RecordingSearchHit(recording: recording, source: source)))
            }
        }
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

    init(_ text: String) {
        let words = Self.words(in: text)
        compact = words.joined()
        wordsByLength = Dictionary(grouping: Set(words), by: { $0.unicodeScalars.count })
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
}
