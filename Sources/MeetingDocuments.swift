import Foundation
import CryptoKit

struct SpeakerProfile: Codable, Identifiable, Equatable {
    let id: String
    var name = ""
    var role = ""

    var displayName: String {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? id : value
    }
}

struct TranscriptDocument: Codable {
    var title: String
    var segments: [Transcriber.Segment]
    var warnings: [String] = []
    var speakerEngine: String? = nil
    var microphoneSeparation: Bool? = nil
    var track: TranscriptionTrack? = nil

    /// 짧은 추임새보다 길게 말한 구간을 들려주되 최대 8초까지만 재생한다.
    var samples: [String: Transcriber.Segment] {
        var result: [String: Transcriber.Segment] = [:]
        for segment in segments where segment.end > segment.start {
            if let current = result[segment.speaker] {
                let best = min(8, current.end - current.start)
                let length = min(8, segment.end - segment.start)
                if best > length || (best == length && current.start <= segment.start) { continue }
            }
            result[segment.speaker] = segment
        }
        return result
    }

    func sample(for speaker: String) -> Transcriber.Segment? { samples[speaker] }

    var speakerIDs: [String] {
        var seen = Set<String>()
        // 미확인은 여러 사람일 수 있는 묶음이므로 한 사람의 이름을 지정하지 않는다.
        return segments.map(\.speaker).filter { !$0.hasSuffix("(미확인)") && seen.insert($0).inserted }
    }

    func text(profiles: [SpeakerProfile] = []) -> String {
        let names = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var lines = ["전사 · \(title)", ""]
        if let track { lines += ["전사 트랙 · \(track.rawValue)", ""] }
        if !warnings.isEmpty { lines += warnings.map { "참고: \($0)" } + [""] }
        for segment in segments {
            let seconds = max(0, Int(segment.start))
            let stamp = String(format: "[%02d:%02d:%02d]", seconds / 3600, seconds / 60 % 60, seconds % 60)
            let profile = names[segment.speaker]
            let name = profile?.displayName ?? segment.speaker
            let role = profile?.role.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            lines.append("\(stamp) \(name)\(role.isEmpty ? "" : " (\(role))"): \(segment.text)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func parse(_ text: String, title: String) throws -> Self {
        let expression = try NSRegularExpression(pattern: #"^\[(\d+):(\d{2}):(\d{2})\]\s+([^:]+):\s*(.*)$"#)
        var segments: [Transcriber.Segment] = []
        for line in text.components(separatedBy: .newlines) {
            let range = NSRange(line.startIndex..., in: line)
            if let match = expression.firstMatch(in: line, range: range) {
                func part(_ index: Int) -> String { String(line[Range(match.range(at: index), in: line)!]) }
                let start = Double((Int(part(1)) ?? 0) * 3600 + (Int(part(2)) ?? 0) * 60 + (Int(part(3)) ?? 0))
                segments.append(.init(start: start, end: start + 8, speaker: part(4), text: part(5)))
            } else if !segments.isEmpty, !line.trimmingCharacters(in: .whitespaces).isEmpty {
                segments[segments.count - 1].text += " " + line
            }
        }
        guard !segments.isEmpty else { throw RecordingError.invalid("전사에서 시간과 화자 정보를 찾지 못했습니다. 먼저 음성을 전사해 주세요.") }
        return Self(title: title, segments: segments)
    }
}

enum MeetingDocuments {
    static let transcriptName = "전사.txt"
    static let legacyTranscriptName = "회의록.txt"
    static let dataName = ".transcript.json"
    static let speakersName = ".speakers.json"
    static let minutesName = "회의록.md"
    static let metadataName = ".minutes.json"
    static let derivedNames = [transcriptName, legacyTranscriptName, dataName, speakersName, minutesName, metadataName,
                               ".meeting-task-state.json"]

    static func saveTranscript(_ document: TranscriptDocument, in folder: URL, offset: Double = 0) throws -> URL {
        try DocumentTransaction.repair(in: folder)
        // 편집한 전체 파일의 전사는 화자 샘플 재생에 쓰는 원본 시간축으로 저장한다.
        var document = document
        if offset != 0 {
            for i in document.segments.indices {
                document.segments[i].start += offset
                document.segments[i].end += offset
            }
        }
        var files = [(dataName, try JSONEncoder().encode(document)), (transcriptName, Data(document.text().utf8))]
        let infoURL = folder.appendingPathComponent(RecordingInfo.fileName)
        if FileManager.default.fileExists(atPath: infoURL.path) {
            var info = try JSONDecoder().decode(RecordingInfo.self, from: RecordingInfo.readMetadata(infoURL))
            if info.transcriptOutdated {
                info.transcriptOutdated = false
                files.append((RecordingInfo.fileName, try JSONEncoder().encode(info)))
            }
        }
        try DocumentTransaction.save(files, in: folder)
        return folder.appendingPathComponent(transcriptName)
    }

    struct SpeakerAssignments: Codable { let fingerprint: String; let profiles: [SpeakerProfile] }
    struct MinutesMetadata: Codable {
        let fingerprint: String
        let provider: String
        let model: String
        let createdAt: Date
    }

    static func transcriptURL(in folder: URL) -> URL? {
        [transcriptName, legacyTranscriptName].map { folder.appendingPathComponent($0) }
            .first { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    static func load(in folder: URL, title: String) throws -> TranscriptDocument {
        try DocumentTransaction.repair(in: folder)
        let json = folder.appendingPathComponent(dataName)
        if FileManager.default.fileExists(atPath: json.path) {
            guard (try json.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 16 * 1_024 * 1_024 else {
                throw RecordingError.invalid("전사 데이터가 너무 큽니다. 녹음을 나누어 전사하세요.")
            }
            let data = try Data(contentsOf: json)
            var document = try JSONDecoder().decode(TranscriptDocument.self, from: data)
            document.title = title
            return document
        }
        guard let url = transcriptURL(in: folder) else { throw RecordingError.invalid("먼저 녹음을 전사해 주세요.") }
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 4 * 1_024 * 1_024 else {
            throw RecordingError.invalid("전사 문서가 너무 큽니다. 녹음을 나누어 전사하세요.")
        }
        return try TranscriptDocument.parse(String(contentsOf: url, encoding: .utf8), title: title)
    }

    static func fingerprint(_ document: TranscriptDocument, profiles: [SpeakerProfile] = []) -> String {
        var content = document
        content.title = ""
        return SHA256.hash(data: Data(content.text(profiles: profiles).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func profiles(for document: TranscriptDocument, in folder: URL) -> [SpeakerProfile] {
        let saved = (try? RecordingInfo.readMetadata(folder.appendingPathComponent(speakersName)))
            .flatMap { try? JSONDecoder().decode(SpeakerAssignments.self, from: $0) }
        // 화자 번호는 재전사 때 달라질 수 있으므로 이전 이름을 임의로 붙이지 않는다.
        let previous = saved != nil && saved?.fingerprint == fingerprint(document) ? saved?.profiles ?? [] : []
        let byID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return document.speakerIDs.map { byID[$0] ?? SpeakerProfile(id: $0) }
    }

    static func saveProfiles(_ profiles: [SpeakerProfile], document: TranscriptDocument, in folder: URL) throws {
        let saved = SpeakerAssignments(fingerprint: fingerprint(document), profiles: profiles)
        try JSONEncoder().encode(saved).write(to: folder.appendingPathComponent(speakersName), options: .atomic)
    }

    static func minutesAreCurrent(document: TranscriptDocument, profiles: [SpeakerProfile], in folder: URL) -> Bool {
        guard let data = try? RecordingInfo.readMetadata(folder.appendingPathComponent(metadataName)),
              let metadata = try? JSONDecoder().decode(MinutesMetadata.self, from: data) else { return false }
        return metadata.fingerprint == fingerprint(document, profiles: profiles)
    }
}
