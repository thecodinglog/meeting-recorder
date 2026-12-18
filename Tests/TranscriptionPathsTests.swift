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

    @Test func crispasrIsFoundInAppSupportOrHomebrew() {
        let home = URL(fileURLWithPath: "/example/home")
        let fresh = TranscriptionPaths(setting: { _ in nil }, home: home, isExecutable: { _ in false })
        #expect(fresh.crispasrPath == "/example/home/Library/Application Support/MeetingRecorder/crispasr/crispasr")
        let brew = TranscriptionPaths(setting: { _ in nil }, home: home, isExecutable: { $0 == "/opt/homebrew/bin/crispasr" })
        #expect(brew.crispasrPath == "/opt/homebrew/bin/crispasr")
        let custom = TranscriptionPaths(setting: { $0 == "transcription.crispasrPath" ? "~/tools/crispasr" : nil },
                                        home: home, isExecutable: { _ in true })
        #expect(custom.crispasrPath == "/example/home/tools/crispasr")
    }

    @Test func whisperStaysDefaultUntilAnotherEngineIsChosen() throws {
        let defaults = try #require(UserDefaults(suiteName: "TranscriptionPathsTests-\(UUID().uuidString)"))
        #expect(TranscriptionEngine.selected(in: defaults) == .whisper)
        defaults.set("cohere", forKey: TranscriptionEngine.key)
        #expect(TranscriptionEngine.selected(in: defaults) == .cohere)
        defaults.set("unknown", forKey: TranscriptionEngine.key)
        #expect(TranscriptionEngine.selected(in: defaults) == .whisper)
    }

    @Test func preferredInstallationWinsWhenBothExist() {
        let paths = TranscriptionPaths(setting: { _ in nil }, home: URL(fileURLWithPath: "/example/home"),
                                       isExecutable: { _ in true })
        #expect(paths.whisperPath == "/opt/homebrew/bin/whisper-cli")
        #expect(paths.pythonPath.contains("/Application Support/"))
    }
}
