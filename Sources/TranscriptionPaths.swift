import Foundation

enum SpeakerEngine: String, CaseIterable, Identifiable {
    case ecapa, community1
    var id: String { rawValue }
    var title: String { self == .ecapa ? "기존 ECAPA" : "Community-1" }

    static func selected(in defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: "transcription.speakerEngine") ?? "") ?? .ecapa
    }
}

/// 음성 인식 모델. 녹음마다가 아니라 앱 전체 설정으로 고른다.
enum TranscriptionEngine: String, CaseIterable, Identifiable {
    case whisper, cohere
    var id: String { rawValue }
    var title: String { self == .whisper ? "Whisper large-v3-turbo" : "Cohere Transcribe 2" }
    static let key = "transcription.engine"

    static func selected(in defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: key) ?? "") ?? .whisper
    }
}

/// Finder에서 실행해도 셸의 PATH나 소스 저장소 위치에 의존하지 않도록 경로를 정한다.
struct TranscriptionPaths {
    let whisperPath: String
    let crispasrPath: String
    let modelsFolder: URL
    let pythonPath: String
    let communityPythonPath: String
    let communityModelFolder: URL

    init(setting: (String) -> String? = { UserDefaults.standard.string(forKey: $0) },
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) {
        func configured(_ key: String) -> String? {
            guard let value = setting(key), !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            if value == "~" { return home.path }
            if value.hasPrefix("~/") { return home.appendingPathComponent(String(value.dropFirst(2))).path }
            return value
        }

        let whisperCandidates = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
        whisperPath = configured("transcription.whisperPath")
            ?? whisperCandidates.first(where: isExecutable) ?? whisperCandidates[0]
        // CrispASR 릴리스는 실행 파일 옆의 dylib를 함께 읽으므로 압축을 푼 폴더째 둔다.
        let crispasrCandidates = [
            home.appendingPathComponent("Library/Application Support/MeetingRecorder/crispasr/crispasr").path,
            "/opt/homebrew/bin/crispasr", "/usr/local/bin/crispasr",
        ]
        crispasrPath = configured("transcription.crispasrPath")
            ?? crispasrCandidates.first(where: isExecutable) ?? crispasrCandidates[0]
        modelsFolder = URL(fileURLWithPath: configured("transcription.modelsFolder")
            ?? home.appendingPathComponent("models").path, isDirectory: true)

        let pythonCandidates = [
            home.appendingPathComponent("Library/Application Support/MeetingRecorder/venv/bin/python").path,
            // 기존 설치를 계속 쓸 수 있게 마지막 후보로만 남긴다.
            home.appendingPathComponent("projects/meeting-recorder/.venv/bin/python").path,
        ]
        pythonPath = configured("transcription.pythonPath")
            ?? pythonCandidates.first(where: isExecutable) ?? pythonCandidates[0]
        communityPythonPath = configured("transcription.communityPythonPath")
            ?? home.appendingPathComponent("Library/Application Support/MeetingRecorder/community1-venv/bin/python").path
        communityModelFolder = URL(fileURLWithPath: configured("transcription.communityModelFolder")
            ?? modelsFolder.appendingPathComponent("speaker-diarization-community-1").path, isDirectory: true)
    }
}
