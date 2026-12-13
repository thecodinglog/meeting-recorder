import CryptoKit
import Foundation

enum MeetingMinutesFreshness: Sendable, Equatable {
    case current, transcriptChanged, speakersChanged, unknown

    var title: String {
        switch self {
        case .current: "회의록 최신"
        case .transcriptChanged: "전사 변경"
        case .speakersChanged: "화자 정보 변경"
        case .unknown: "최신 여부 미확인"
        }
    }

    var warning: String? {
        switch self {
        case .current: nil
        case .transcriptChanged: "회의록 작성 후 전사가 변경되었습니다."
        case .speakersChanged: "회의록 작성 후 화자 이름이나 역할이 변경되었습니다."
        case .unknown: "이 회의록에 최신 전사와 화자 정보가 반영됐는지 확인할 수 없습니다."
        }
    }

    /// 이름을 입력할 때마다 긴 전사를 다시 해시하지 않도록 작성 당시 화자 정보의 해시만 대조한다.
    enum Reference {
        case speakers(String)
        case transcriptChanged
        case unknown

        func status(for profiles: [SpeakerProfile]) -> MeetingMinutesFreshness {
            switch self {
            case .speakers(let digest):
                return digest == MeetingMinutesFreshness.speakerFingerprint(profiles) ? .current : .speakersChanged
            case .transcriptChanged: return .transcriptChanged
            case .unknown: return .unknown
            }
        }
    }

    static func speakerFingerprint(_ profiles: [SpeakerProfile]) -> String {
        let fields = profiles.map { [$0.id, $0.displayName, $0.role.trimmingCharacters(in: .whitespacesAndNewlines)] }
        guard let encoded = try? JSONEncoder().encode(fields) else { return "" }
        return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    static func reference(_ metadata: MeetingDocuments.MinutesMetadata, document: TranscriptDocument,
                          profiles: [SpeakerProfile], transcriptFingerprint: String? = nil) -> Reference {
        if let transcript = metadata.transcriptFingerprint, let speakers = metadata.speakerFingerprint {
            guard transcript.utf8.count == 64, speakers.utf8.count == 64,
                  transcript.allSatisfy(\.isHexDigit), speakers.allSatisfy(\.isHexDigit) else { return .unknown }
            guard transcript == (transcriptFingerprint ?? MeetingDocuments.fingerprint(document)) else {
                return .transcriptChanged
            }
            return .speakers(speakers)
        }
        // 구버전에는 전사와 화자를 합친 해시만 있다. 값이 다르면 변경 원인을 구분할 수 없다.
        guard metadata.fingerprint == MeetingDocuments.fingerprint(document, profiles: profiles) else { return .unknown }
        return .speakers(speakerFingerprint(profiles))
    }

    /// 내보내기와 비교 직전에 저장된 파일을 다시 읽어 외부 전사 편집도 확인한다.
    static func check(_ recording: SavedRecording) async -> Self {
        guard !recording.transcriptOutdated else { return .transcriptChanged }
        let folder = recording.folder
        do {
            try Task.checkCancellation()
            try DocumentTransaction.repair(in: folder)
            let file = folder.appendingPathComponent(MeetingDocuments.metadataName)
            let metadata = try JSONDecoder().decode(MeetingDocuments.MinutesMetadata.self, from: RecordingInfo.readMetadata(file))
            guard MeetingDocuments.transcriptURL(in: folder) != nil,
                  FileManager.default.fileExists(atPath: folder.appendingPathComponent(MeetingDocuments.minutesName).path)
            else { return .unknown }
            let document = try MeetingDocuments.load(in: folder, title: recording.title)
            try Task.checkCancellation()
            let digest = MeetingDocuments.fingerprint(document)
            let profiles = try MeetingDocuments.readProfiles(for: document, in: folder, transcriptFingerprint: digest)
            return reference(metadata, document: document, profiles: profiles, transcriptFingerprint: digest).status(for: profiles)
        } catch { return .unknown }
    }
}
