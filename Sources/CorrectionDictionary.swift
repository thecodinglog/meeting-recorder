import Foundation

struct CorrectionRule: Identifiable, Codable, Equatable {
    let id: UUID
    let source: String
    let replacement: String
    let project: String
}

struct CorrectionDictionary {
    private static let key = "transcript.correctionRules"
    private(set) var rules: [CorrectionRule]

    init(preferences: UserDefaults = .standard) {
        rules = preferences.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([CorrectionRule].self, from: $0)
        } ?? []
    }

    mutating func register(_ source: String, as replacement: String, project: String,
                           preferences: UserDefaults = .standard) throws {
        let from = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let to = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [from, to].allSatisfy({ !$0.isEmpty && $0.count <= 100 && $0.rangeOfCharacter(from: .newlines) == nil }),
              from != to else { throw RecordingError.invalid("서로 다른 두 표현을 각각 1~100자로 입력하세요.") }
        var updated = rules
        let duplicate = updated.firstIndex { $0.source == from && $0.project == project }
        let rule = CorrectionRule(id: duplicate.map { updated[$0].id } ?? UUID(), source: from,
                                  replacement: to, project: project)
        if let duplicate { updated[duplicate] = rule } else { updated.append(rule) }
        try save(updated, preferences: preferences)
    }

    mutating func remove(_ rule: CorrectionRule, preferences: UserDefaults = .standard) throws {
        try save(rules.filter { $0.id != rule.id }, preferences: preferences)
    }

    private mutating func save(_ updated: [CorrectionRule], preferences: UserDefaults) throws {
        let data = try JSONEncoder().encode(updated)
        guard updated.count <= 1_000, data.count <= 1_024 * 1_024 else {
            throw RecordingError.invalid("사전이 가득 찼습니다. 사용하지 않는 표현을 지워 주세요.")
        }
        preferences.set(data, forKey: Self.key)
        rules = updated
    }

    func applicable(to project: String) -> [CorrectionRule] {
        let local = rules.filter { !$0.project.isEmpty && $0.project == project }
        let overrides = Set(local.map(\.source))
        return local + rules.filter { $0.project.isEmpty && !overrides.contains($0.source) }
    }

    /// 사용자가 미리보기를 요청할 때만 현재 전사를 한 번 읽는다.
    func preview(_ document: TranscriptDocument, project: String) async throws -> [TranscriptChange] {
        let rules = applicable(to: project)
        guard !rules.isEmpty else { return [] }
        let matcher = CorrectionMatcher(rules)
        var result: [TranscriptChange] = []
        var remaining = 16 * 1_024 * 1_024
        for (index, segment) in document.segments.enumerated() {
            try Task.checkCancellation()
            if let text = try matcher.replace(segment.text, remaining: &remaining) {
                var updated = segment
                updated.text = text
                result.append(.init(id: index, before: segment, after: updated))
            }
        }
        return result
    }
}

/// 같은 위치에서는 가장 긴 표현을 선택하고, 바꾼 말은 다시 교정하지 않는다.
private struct CorrectionMatcher {
    private struct Node {
        var next: [Character: Int] = [:]
        var replacement: String?
    }
    private var nodes = [Node()]

    init(_ rules: [CorrectionRule]) {
        for rule in rules {
            var node = 0
            for character in rule.source {
                if let child = nodes[node].next[character] {
                    node = child
                } else {
                    let child = nodes.count
                    nodes[node].next[character] = child
                    nodes.append(Node())
                    node = child
                }
            }
            nodes[node].replacement = rule.replacement
        }
    }

    func replace(_ text: String, remaining: inout Int) throws -> String? {
        var start = text.startIndex, copied = start
        var result = ""
        var steps = 0
        while start < text.endIndex {
            if steps.isMultiple(of: 1024) { try Task.checkCancellation() }
            steps += 1
            var cursor = start, node = 0
            var match: (String.Index, String)?
            while cursor < text.endIndex, let child = nodes[node].next[text[cursor]] {
                node = child
                cursor = text.index(after: cursor)
                if let replacement = nodes[node].replacement { match = (cursor, replacement) }
            }
            guard let (end, replacement) = match else {
                start = text.index(after: start)
                continue
            }
            remaining -= text[copied..<start].utf8.count + replacement.utf8.count
            guard remaining >= 0 else { throw RecordingError.invalid("교정 결과가 너무 큽니다. 사전의 변경 표현을 확인하세요.") }
            result += text[copied..<start]
            result += replacement
            start = end
            copied = end
        }
        guard copied != text.startIndex else { return nil }
        remaining -= text[copied...].utf8.count
        result += text[copied...]
        return result == text ? nil : result
    }
}
