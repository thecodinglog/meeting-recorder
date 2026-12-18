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
    var transcriptionModel: String? = nil
    // 외부에서 전사.txt만 수정한 경우 기존 화자 정보를 한 번 연결한다.
    var priorSpeakerFingerprint: String? = nil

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
        let expression = try NSRegularExpression(pattern: #"^\[([0-9]{1,6}):([0-5][0-9]):([0-5][0-9])\]\s+([^:]+):\s*(.*)$"#)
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
    static let originalTextName = "전사 원본.txt"
    static let originalDataName = ".transcript-original.json"
    static let speakersName = ".speakers.json"
    static let minutesName = "회의록.md"
    static let metadataName = ".minutes.json"
    static let derivedNames = [transcriptName, legacyTranscriptName, dataName, speakersName, minutesName, metadataName,
                               originalTextName, originalDataName, MeetingMinutesHistory.fileName]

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
        var files = try transcriptFiles(document, in: folder)
        let infoURL = folder.appendingPathComponent(RecordingInfo.fileName)
        if FileManager.default.fileExists(atPath: infoURL.path) {
            var info = try JSONDecoder().decode(RecordingInfo.self, from: RecordingInfo.readMetadata(infoURL))
            if info.transcriptOutdated {
                info.transcriptOutdated = false
                files.append((RecordingInfo.fileName, try JSONEncoder().encode(info)))
            }
        }
        let preserving = files.contains { $0.0 == originalTextName }
        try DocumentTransaction.save(files, in: folder) {
            if preserving, [originalTextName, originalDataName].contains(where: {
                FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
            }) {
                throw RecordingError.invalid("먼저 저장한 전사 원본이 있습니다. 녹음을 다시 열어 주세요.")
            }
        }
        return folder.appendingPathComponent(transcriptName)
    }

    static func transcriptFiles(_ document: TranscriptDocument, in folder: URL) throws -> [(String, Data)] {
        var current = document
        current.priorSpeakerFingerprint = nil
        let text = Data(current.text().utf8)
        let json = try JSONEncoder().encode(current)
        guard max(json.count, text.count) <= 16 * 1_024 * 1_024 else {
            throw RecordingError.invalid("전사 데이터가 너무 큽니다.")
        }
        // 본문을 먼저 쓰면 JSON보다 나중에 변경된 외부 편집본을 구별할 수 있다.
        var files = [(transcriptName, text), (dataName, json)]
        let fm = FileManager.default
        guard !fm.fileExists(atPath: folder.appendingPathComponent(originalTextName).path),
              !fm.fileExists(atPath: folder.appendingPathComponent(originalDataName).path) else { return files }
        let previousJSON = folder.appendingPathComponent(dataName)
        let oldText = try transcriptURL(in: folder).map { try read($0, maxMiB: 16) }
        let oldData: Data
        if fm.fileExists(atPath: previousJSON.path) {
            oldData = try read(previousJSON, maxMiB: 16)
        } else if let oldText, let parsed = try? TranscriptDocument.parse(String(decoding: oldText, as: UTF8.self), title: current.title) {
            oldData = try JSONEncoder().encode(parsed)
        } else {
            oldData = json
        }
        files.append((originalTextName, oldText ?? text))
        files.append((originalDataName, oldData))
        return files
    }

    static func read(_ file: URL, maxMiB: Int) throws -> Data {
        let limit = maxMiB * 1_024 * 1_024
        let values = try FileManager.default.attributesOfItem(atPath: file.path)
        guard values[.type] as? FileAttributeType == .typeRegular,
              let size = values[.size] as? Int, size <= limit else {
            throw RecordingError.invalid("문서 파일 크기와 형식을 확인하세요. \(file.lastPathComponent)")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: size + 1) ?? Data()
        guard data.count == size else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    struct SpeakerAssignments: Codable { let fingerprint: String; let profiles: [SpeakerProfile] }
    /// 예전 버전이 녹음 폴더에 남긴 AI 전송 이력 파일. 기능은 제거했지만 이동·백업 복원이 실패하지 않도록 허용한다.
    static let legacyAIEventsName = ".meeting-ai-events.json"

    /// 직접 입력한 모델 값에서 경로나 임의의 문장이 표시되는 일을 피한다.
    static func displayModel(_ model: String) -> String {
        let value = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "기본 모델 (자동)" }
        guard value.utf8.count <= 96, value.range(of: #"^[a-zA-Z][a-zA-Z0-9_.:-]*$"#,
                                                 options: .regularExpression) != nil else { return "직접 입력 모델" }
        return value
    }

    struct MinutesMetadata: Codable, Sendable {
        let fingerprint: String
        let provider: String
        let model: String
        let createdAt: Date
        var privacy: MeetingPrivacyStatus?
        var transcriptFingerprint: String?
        var speakerFingerprint: String?

        var summary: String {
            let source = MeetingLLMProvider(rawValue: provider)?.title ?? "AI 정보 없음"
            let selected = provider.isEmpty ? "모델 미상" : MeetingDocuments.displayModel(model)
            return "\(createdAt.formatted(date: .abbreviated, time: .standard)) · \(source) · \(selected) · \(privacy?.title ?? "가림 기록 없음")"
        }
    }

    static func transcriptURL(in folder: URL) -> URL? {
        [transcriptName, legacyTranscriptName].map { folder.appendingPathComponent($0) }
            .first { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
    }

    static func load(in folder: URL, title: String) throws -> TranscriptDocument {
        try DocumentTransaction.repair(in: folder)
        let json = folder.appendingPathComponent(dataName)
        if FileManager.default.fileExists(atPath: json.path) {
            let data = try read(json, maxMiB: 16)
            var document = try JSONDecoder().decode(TranscriptDocument.self, from: data)
            if let file = transcriptURL(in: folder), file.lastPathComponent == transcriptName,
               let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               let saved = try json.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified > saved {
                let text = String(decoding: try read(file, maxMiB: 16), as: UTF8.self)
                if text != document.text() {
                    var edited = try TranscriptDocument.parse(text, title: title)
                    document.priorSpeakerFingerprint = fingerprint(document)
                    // 전사.txt는 정수 초만 표시하므로 같은 시각의 기존 정밀 타임코드를 보존한다.
                    var cursor = 0
                    for i in edited.segments.indices {
                        let start = edited.segments[i].start
                        while cursor < document.segments.count, floor(document.segments[cursor].start) < start {
                            cursor += 1
                        }
                        guard cursor < document.segments.count, floor(document.segments[cursor].start) == start else { continue }
                        edited.segments[i].start = document.segments[cursor].start
                        edited.segments[i].end = document.segments[cursor].end
                        cursor += 1
                    }
                    document.segments = edited.segments
                }
            }
            document.title = title
            return document
        }
        guard let url = transcriptURL(in: folder) else { throw RecordingError.invalid("먼저 녹음을 전사해 주세요.") }
        guard let text = String(data: try read(url, maxMiB: 4), encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return try TranscriptDocument.parse(text, title: title)
    }

    static func fingerprint(_ document: TranscriptDocument, profiles: [SpeakerProfile] = []) -> String {
        var content = document
        content.title = ""
        return SHA256.hash(data: Data(content.text(profiles: profiles).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func profiles(for document: TranscriptDocument, in folder: URL, transcriptFingerprint: String? = nil) -> [SpeakerProfile] {
        (try? readProfiles(for: document, in: folder, transcriptFingerprint: transcriptFingerprint))
            ?? document.speakerIDs.map { SpeakerProfile(id: $0) }
    }

    static func readProfiles(for document: TranscriptDocument, in folder: URL, transcriptFingerprint: String?) throws -> [SpeakerProfile] {
        let file = folder.appendingPathComponent(speakersName)
        var saved: SpeakerAssignments?
        if FileManager.default.fileExists(atPath: file.path) {
            do { saved = try JSONDecoder().decode(SpeakerAssignments.self, from: RecordingInfo.readMetadata(file)) }
            catch { throw RecordingError.invalid("저장된 화자 정보를 읽지 못했습니다. 이름과 역할을 확인하세요.") }
        }
        // 화자 번호는 재전사 때 달라질 수 있으므로 이전 이름을 임의로 붙이지 않는다.
        let previous = saved.flatMap {
            $0.fingerprint == document.priorSpeakerFingerprint || $0.fingerprint == (transcriptFingerprint ?? fingerprint(document))
                ? $0.profiles : nil
        } ?? []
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
        return MeetingMinutesFreshness.reference(metadata, document: document, profiles: profiles).status(for: profiles) == .current
    }
}

enum MeetingPrivacyStatus: String, Codable, Sendable {
    case masked, reviewed, original

    var title: String {
        switch self {
        case .masked: "가림 적용"
        case .reviewed: "검토 후 원문 사용"
        case .original: "원문 사용"
        }
    }
}
