import Foundation

/// 시각은 현재 재생 파일 기준이다. A를 포함하고 B에 이르면 다시 A로 돌아간다.
struct RecordingRange: Identifiable, Codable, Equatable, Sendable {
    static let minimumDuration = 0.5
    static let nameLimit = 100
    var id = UUID()
    var name: String
    var start: Double
    var end: Double

    func contains(_ time: Double) -> Bool { time >= start && time < end }

    var validName: Bool {
        !name.isEmpty && name.utf8.count <= 800 && name.count <= Self.nameLimit &&
            name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
            name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    func playable(in duration: Double) -> Self? {
        guard duration.isFinite, duration > 0, start.isFinite, start >= 0, end.isFinite, end < 1e9 else { return nil }
        var value = self
        value.end = min(duration, end)
        guard value.end - start >= Self.minimumDuration - 1e-9 else { return nil }
        return value
    }
}

enum RecordingRanges {
    static let fileName = ".important-ranges.json"
    private static let limit = 1_000

    static func read(in folder: URL) throws -> [RecordingRange] {
        let file = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let values = try JSONDecoder().decode([RecordingRange].self, from: RecordingInfo.readMetadata(file))
        guard values.count <= limit, Set(values.map(\.id)).count == values.count,
              values.allSatisfy({ $0.validName && $0.playable(in: $0.end) != nil }) else {
            throw RecordingError.invalid("중요 구간 파일의 이름과 시각을 확인하세요.")
        }
        return values
    }

    static func updating(_ range: RecordingRange, removing: Bool = false, in folder: URL,
                         duration: Double) throws -> [RecordingRange] {
        var values = try read(in: folder)
        if removing {
            values.removeAll { $0.id == range.id }
        } else {
            guard var valid = range.playable(in: duration), valid.end == range.end else {
                throw RecordingError.invalid("녹음 안에서 0.5초 이상의 구간을 선택하세요.")
            }
            valid.name = valid.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard valid.validName else {
                throw RecordingError.invalid("중요 구간 이름을 한 줄로 100자 이내로 입력하세요.")
            }
            if let index = values.firstIndex(where: { $0.id == valid.id }) {
                values[index] = valid
            } else {
                values.append(valid)
            }
        }
        values.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        try write(values, in: folder)
        return values
    }

    /// 편집본에 남은 부분만 이동한다. 반복하기에 너무 짧은 조각과 원래 시각은 편집 전 백업에 남는다.
    static func trim(in folder: URL, start: Double, end: Double) throws {
        guard start.isFinite, start >= 0, end.isFinite, end > start else {
            throw RecordingError.invalid("남길 구간의 시작과 끝을 확인하세요.")
        }
        let values = try read(in: folder)
        guard !values.isEmpty else { return }
        let kept = values.compactMap { item -> RecordingRange? in
            var value = item
            value.start = max(0, item.start - start)
            value.end -= start
            return value.playable(in: end - start)
        }
        try write(kept, in: folder)
    }

    private static func write(_ values: [RecordingRange], in folder: URL) throws {
        let data = try JSONEncoder().encode(values)
        guard values.count <= limit, data.count <= 1_024 * 1_024 else {
            throw RecordingError.invalid("중요 구간 저장 한도에 도달했습니다. 이전 구간을 정리하세요.")
        }
        try data.write(to: folder.appendingPathComponent(fileName), options: .atomic)
    }
}

/// 재생 중 찍은 A와 B를 저장 전에도 움직일 수 있다. 자르기 핸들과 별개로 유지한다.
struct RecordingRangeBounds: Equatable {
    var start: Double?
    var end: Double?

    mutating func capture(starting: Bool, at time: Double, duration: Double) -> Bool {
        guard time.isFinite, time >= 0, duration.isFinite, time <= duration else { return false }
        if starting {
            guard time + RecordingRange.minimumDuration <= duration else { return false }
            start = time
            if let end, end < time + RecordingRange.minimumDuration { self.end = nil }
        } else {
            guard let start, time >= start + RecordingRange.minimumDuration else { return false }
            end = time
        }
        return true
    }

    mutating func move(starting: Bool, to time: Double, duration: Double) {
        let minimum = RecordingRange.minimumDuration
        guard duration.isFinite, duration >= minimum, time.isFinite else { return }
        let rounded = (time * 10).rounded() / 10
        if starting {
            start = max(0, min(rounded, min(duration, end ?? duration) - minimum))
        } else if let start {
            end = min(duration, max(rounded, start + minimum))
        }
    }
}
