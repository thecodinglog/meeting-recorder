import Foundation

/// 전사와 회의록의 시각은 원본 기준이다. 재생과 강조에는 편집본 기준 시각을 쓴다.
struct TranscriptPlayback {
    struct Cue: Identifiable {
        let id: Int
        let start: Double
        let end: Double
        let speaker: String
        let text: String
        /// 누른 발화가 바로 들리고 현재 발화로 강조되도록 시작 시각부터 재생한다.
        var playFrom: Double { start }
    }

    let id = UUID()
    private(set) var cues: [Cue] = []
    private(set) var speakers: [String] = []

    init() {}

    init(segments: [Transcriber.Segment], offset: Double, duration: Double) throws {
        var seen = Set<String>()
        for (i, segment) in segments.enumerated() {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            let start = max(0, segment.start - offset)
            let end = min(duration, segment.end - offset)
            guard end > start else { continue }
            if seen.insert(segment.speaker).inserted { speakers.append(segment.speaker) }
            cues.append(Cue(id: i, start: start, end: end, speaker: segment.speaker, text: segment.text))
        }
        if !cues.indices.dropFirst().allSatisfy({ cues[$0 - 1].start <= cues[$0].start }) {
            cues.sort { $0.start < $1.start }
        }
    }

    // 근거 시각은 시:분:초 또는 [분:초]로 표기한다. 본문의 일반 시각(예: 오후 3:20)은 제외한다.
    private static let timestamp = try! NSRegularExpression(
        pattern: #"(?<![0-9:])(?:[0-9]{1,4}:[0-5][0-9]:[0-5][0-9]|(?<=\[)[0-9]{1,3}:[0-5][0-9](?=\]))(?![0-9:])"#)

    static func firstTimestamp(_ text: String) -> Double? {
        guard let match = timestamp.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return seconds(text[range])
    }

    private static func seconds(_ stamp: Substring) -> Double {
        stamp.split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
    }

    init(minutes: String, offset: Double, duration: Double) throws {
        var lines: [Cue] = []
        minutes.enumerateLines { line, stop in
            if Task.isCancelled || lines.count >= 10_000 { stop = true; return }
            let range = NSRange(line.startIndex..., in: line)
            Self.timestamp.enumerateMatches(in: line, range: range) { match, _, done in
                guard let match, let range = Range(match.range, in: line) else { return }
                let stamp = Self.seconds(line[range])
                // 문서에 저장된 시각은 정수 초로 내림되어 있다.
                guard stamp >= floor(offset), stamp < offset + duration else { return }
                let start = max(0, stamp - offset)
                lines.append(Cue(id: lines.count, start: start, end: min(duration, start + 3),
                                 speaker: "", text: line))
                if lines.count >= 10_000 { done.pointee = true }
            }
        }
        try Task.checkCancellation()
        guard lines.count < 10_000 else { throw RecordingError.invalid("회의록에 근거 시각이 너무 많습니다. 원본 문서를 열어 주세요.") }
        cues = lines.sorted { $0.start < $1.start }
    }

    /// 파일 읽기와 검색을 메인 액터 밖에서 수행한다. 접힌 상태에서는 호출하지 않는다.
    static func load(segments: [Transcriber.Segment], minutesURL: URL?, offset: Double, duration: Double) async throws -> Self {
        guard let minutesURL else { return try Self(segments: segments, offset: offset, duration: duration) }
        let file = try FileHandle(forReadingFrom: minutesURL)
        defer { try? file.close() }
        let limit = 4 * 1_024 * 1_024
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw RecordingError.invalid("회의록이 너무 큽니다. 회의록 문서를 직접 열어 주세요.") }
        return try Self(minutes: String(decoding: data, as: UTF8.self), offset: offset, duration: duration)
    }

    func filtered(query: String, speaker: String, names: [String: String]) async throws -> [Cue] {
        let matcher = RecordingTextQuery(query)
        if matcher.isEmpty, speaker.isEmpty { return cues }
        var matches: [Cue] = []
        for cue in cues where speaker.isEmpty || cue.speaker == speaker {
            try Task.checkCancellation()
            if !matcher.isEmpty {
                let name = names[cue.speaker] ?? ""
                guard try matcher.matches("\(cue.speaker) \(name) \(cue.text)") else { continue }
            }
            matches.append(cue)
        }
        return matches
    }

    /// 재생기의 위치 갱신 때마다 발화 전체를 훑지 않는다.
    static func current(in cues: [Cue], at time: Double) -> Int? {
        var low = 0, high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        guard low > 0, time < cues[low - 1].end else { return nil }
        return cues[low - 1].id
    }
}

enum TranscriptClip {
    static func destination(in folder: URL, title: String, start: Double, end: Double) -> URL {
        func timestamp(_ time: Double) -> String {
            let seconds = Int(max(0, time))
            return String(format: "%02d-%02d-%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        let safe = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let base = "\(safe.prefix(48)) \(timestamp(start)) ~ \(timestamp(end))"
        var file = folder.appendingPathComponent(base + ".m4a")
        var number = 1
        while FileManager.default.fileExists(atPath: file.path) {
            number += 1
            file = folder.appendingPathComponent("\(base) (\(number)).m4a")
        }
        return file
    }

    static func export(_ recording: SavedRecording, start: Double, end: Double, to output: URL,
                       managedFolders: [URL] = []) async throws {
        let manager = FileManager.default
        let directory = output.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        for folder in managedFolders + [recording.folder.deletingLastPathComponent()] {
            let root = folder.resolvingSymlinksInPath().standardizedFileURL
            guard directory.path != root.path, !directory.path.hasPrefix(root.path + "/") else {
                throw RecordingError.invalid("녹음 보관 폴더 밖에서 구간을 저장할 위치를 선택하세요.")
            }
        }
        guard !manager.fileExists(atPath: output.path), output.pathExtension.lowercased() == "m4a" else {
            throw RecordingError.invalid("새 M4A 파일 이름이 필요합니다. 저장 위치를 다시 선택하세요.")
        }
        let duration = try await RecordingStore.duration(recording.audio)
        guard start.isFinite, end.isFinite, start >= 0, end <= duration + 0.01, end - start >= 0.1 else {
            throw RecordingError.invalid("저장할 구간을 다시 선택하세요.")
        }
        // 같은 볼륨의 임시 파일에 먼저 저장해 실패하거나 이름이 겹쳐도 기존 파일을 보존한다.
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).m4a")
        defer { try? manager.removeItem(at: temporary) }
        try await RecordingStore.export(recording.audio, start: start, end: min(end, duration), to: temporary)
        try Task.checkCancellation()
        try manager.moveItem(at: temporary, to: output)
    }
}
