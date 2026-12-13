import Foundation

struct TranscriptChange: Identifiable, Equatable {
    let id: Int
    let before: Transcriber.Segment
    let after: Transcriber.Segment

    static func edit(_ document: TranscriptDocument, index: Int, text: String, speaker: String) throws -> Self {
        guard document.segments.indices.contains(index) else { throw RecordingError.invalid("발화를 다시 선택하세요.") }
        let text = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let speaker = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !speaker.isEmpty, speaker.count <= 100, !speaker.contains(":"),
              speaker.rangeOfCharacter(from: .newlines) == nil else {
            throw RecordingError.invalid("발화 내용과 화자를 입력하세요. 화자에는 콜론과 줄바꿈을 사용할 수 없습니다.")
        }
        let before = document.segments[index]
        var after = before
        after.text = text
        after.speaker = speaker
        return Self(id: index, before: before, after: after)
    }
}

enum TranscriptEdit {
    private struct Stamp: Equatable {
        let number: UInt64?
        let size: Int?
        let changed: Date?

        init?(_ url: URL) {
            guard let values = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            number = values[.systemFileNumber] as? UInt64
            size = values[.size] as? Int
            changed = values[.modificationDate] as? Date
        }
    }

    static func save(_ changes: [TranscriptChange], document: TranscriptDocument, profiles: [SpeakerProfile],
                     recording: SavedRecording) async throws -> URL {
        let folder = recording.folder
        let conflict = RecordingError.invalid("녹음이나 전사가 변경되었습니다. 목록을 새로 고친 뒤 다시 시도하세요.")
        guard !recording.transcriptOutdated, !RecordingRecovery.isPending(in: folder),
              try RecordingStore.recording(in: folder) == recording else { throw conflict }
        try DocumentTransaction.repair(in: folder)
        let files = [MeetingDocuments.dataName, MeetingDocuments.transcriptName, MeetingDocuments.legacyTranscriptName,
                     MeetingDocuments.speakersName, MeetingDocuments.originalDataName, MeetingDocuments.originalTextName,
                     RecordingInfo.fileName].map { folder.appendingPathComponent($0) }
        let stamps = files.map(Stamp.init)
        var updated = try MeetingDocuments.load(in: folder, title: recording.title)
        guard updated.segments == document.segments, updated.track == document.track else { throw conflict }
        guard !changes.isEmpty else { throw RecordingError.invalid("수정할 발화를 선택하세요.") }
        for edit in changes {
            guard updated.segments.indices.contains(edit.id), updated.segments[edit.id] == edit.before,
                  edit.before.start == edit.after.start, edit.before.end == edit.after.end else { throw conflict }
            updated.segments[edit.id] = edit.after
        }
        let known = Dictionary(profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let speakers = updated.speakerIDs.map { known[$0] ?? SpeakerProfile(id: $0) }
        let assignments = MeetingDocuments.SpeakerAssignments(
            fingerprint: MeetingDocuments.fingerprint(updated), profiles: speakers)
        let data = try JSONEncoder().encode(assignments)
        guard data.count <= 1_024 * 1_024 else { throw RecordingError.invalid("화자 정보가 너무 큽니다.") }
        var output = try MeetingDocuments.transcriptFiles(updated, in: folder)
        output.append((MeetingDocuments.speakersName, data))
        try DocumentTransaction.save(output, in: folder) {
            try Task.checkCancellation()
            guard stamps == files.map(Stamp.init), !RecordingRecovery.isPending(in: folder),
                  try RecordingStore.recording(in: folder) == recording else { throw conflict }
        }
        return folder.appendingPathComponent(MeetingDocuments.transcriptName)
    }
}
