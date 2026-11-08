import Foundation
import Testing
@testable import MeetingRecorder

struct TranscriptionPathsTests {
    @Test func freshInstallDoesNotRequireSourceCheckout() {
        let paths = TranscriptionPaths(setting: { _ in nil }, home: URL(fileURLWithPath: "/example/home"),
                                       isExecutable: { _ in false })
        #expect(paths.pythonPath == "/example/home/Library/Application Support/MeetingRecorder/venv/bin/python")
        #expect(paths.modelsFolder.path == "/example/home/models")
        #expect(paths.communityPythonPath == "/example/home/Library/Application Support/MeetingRecorder/community1-venv/bin/python")
        #expect(paths.communityModelFolder.path == "/example/home/models/speaker-diarization-community-1")
    }

    @Test func intelHomebrewAndLegacyPythonRemainUsable() {
        let paths = TranscriptionPaths(setting: { _ in nil }, home: URL(fileURLWithPath: "/example/home"),
                                       isExecutable: { $0.hasPrefix("/usr/local/") || $0.contains("/.venv/") })
        #expect(paths.whisperPath == "/usr/local/bin/whisper-cli")
        #expect(paths.pythonPath == "/example/home/projects/meeting-recorder/.venv/bin/python")
    }

    @Test func explicitPathsWithSpacesOverrideAutomaticDiscovery() {
        let preferences = [
            "transcription.whisperPath": "/custom tools/whisper-cli",
            "transcription.modelsFolder": "~/custom models",
            "transcription.pythonPath": "/custom tools/venv/bin/python",
            "transcription.communityPythonPath": "~/custom tools/community/bin/python",
            "transcription.communityModelFolder": "~/custom models/community-1",
        ]
        let paths = TranscriptionPaths(setting: { preferences[$0] }, home: URL(fileURLWithPath: "/example/home"),
                                       isExecutable: { _ in false })
        #expect(paths.whisperPath == "/custom tools/whisper-cli")
        #expect(paths.modelsFolder.path == "/example/home/custom models")
        #expect(paths.pythonPath == "/custom tools/venv/bin/python")
        #expect(paths.communityPythonPath == "/example/home/custom tools/community/bin/python")
        #expect(paths.communityModelFolder.path == "/example/home/custom models/community-1")
    }

    @Test func preferredInstallationWinsWhenBothExist() {
        let paths = TranscriptionPaths(setting: { _ in nil }, home: URL(fileURLWithPath: "/example/home"),
                                       isExecutable: { _ in true })
        #expect(paths.whisperPath == "/opt/homebrew/bin/whisper-cli")
        #expect(paths.pythonPath.contains("/Application Support/"))
    }
}
