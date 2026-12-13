import AVFoundation
import Testing
@testable import MeetingRecorder

private struct ImportFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("RecordingImportTests-\(UUID().uuidString)")
    var library: URL { root.appendingPathComponent("library") }
    var external: URL { root.appendingPathComponent("external") }

    init() throws {
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
    func prepare(_ source: URL) async throws -> URL {
        try await RecordingImport.prepare(source, in: library, managedFolders: [library])
    }
    func audio(_ url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        pcm.frameLength = pcm.frameCapacity
        for i in 0..<Int(pcm.frameLength) { pcm.floatChannelData![0][i] = 0.1 * sin(Float(i) * 2 * .pi * 440 / 48_000) }
        let settings: [String: Any] = url.pathExtension == "m4a"
            ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1]
            : format.settings
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: pcm)
    }
}

struct RecordingImportTests {
    @Test @MainActor func importedFileAppearsAfterReloadAndSupportsSpeakerProfilesAndMinutes() async throws {
        let f = try ImportFixture(); defer { f.cleanup() }
        let source = f.external.appendingPathComponent("외부 회의.wav")
        try f.audio(source)
        let originalBytes = try Data(contentsOf: source)
        let folder = try await f.prepare(source)
        let item = try RecordingStore.recording(in: folder)
        #expect(item.title == "외부 회의")
        #expect(item.audio.lastPathComponent == "전체.m4a")
        #expect(abs(try await RecordingStore.duration(item.audio) - 1) < 0.1)
        let document = TranscriptDocument(title: item.title,
            segments: [.init(start: 0.12, end: 0.85, speaker: "화자1", text: "금요일까지 확인합니다.")],
            speakerEngine: "기존 ECAPA")
        _ = try MeetingDocuments.saveTranscript(document, in: folder)
        let library = RecordingLibrary(baseFolder: f.library, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        #expect(library.items.count == 1)
        #expect(library.selected?.folder == folder)
        #expect(library.transcripts.count == 1)
        let notes = MeetingNotesModel()
        notes.load(library.selected)
        #expect(notes.document?.speakerEngine == "기존 ECAPA")
        notes.profiles[0].name = "민수"
        try notes.persistProfileChanges()
        let request = MeetingMinutesRequest(title: item.title, provider: .codex, model: "", extraRequest: "")
        let minutes = try await request.run(in: folder, progress: { _ in }) { transcript, profiles, _, _, _, _ in
            #expect(transcript.segments[0].start == 0.12)
            #expect(transcript.segments[0].end == 0.85)
            #expect(profiles[0].name == "민수")
            return "# 회의록\n민수: 금요일까지 확인"
        }
        await library.refreshDocument(at: minutes)
        notes.refreshMinutes(in: folder)
        #expect(notes.isCurrent)
        #expect(notes.minutesURL == folder.appendingPathComponent(MeetingDocuments.minutesName))
        #expect(library.minutesFolders.contains(folder))
        #expect(try Data(contentsOf: source) == originalBytes)
        #expect(try await f.prepare(source) == folder)
        let reloaded = RecordingLibrary(baseFolder: f.library, automaticMaintenance: false, playbackMuted: true)
        await reloaded.refresh()
        #expect(reloaded.items.count == 1)
        #expect(reloaded.minutesFolders.contains(folder))
    }

    @Test func importedFoldersKeepTracksOffsetsAndDocumentsWithoutCopyingOtherFiles() async throws {
        let f = try ImportFixture(); defer { f.cleanup() }
        let source = f.external.appendingPathComponent("회의", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for name in ["전체.m4a", "마이크.m4a", "시스템.m4a"] { try f.audio(source.appendingPathComponent(name)) }
        let offsets = Data(#"{"마이크.m4a":0.25,"시스템.m4a":0}"#.utf8)
        try offsets.write(to: source.appendingPathComponent(".tracks.json"))
        let minutes = Data("# 기존 회의록".utf8)
        try minutes.write(to: source.appendingPathComponent(MeetingDocuments.minutesName))
        try Data("별도 파일".utf8).write(to: source.appendingPathComponent("other.txt"))
        let folder = try await f.prepare(source)
        #expect(folder != source)
        for name in ["전체.m4a", "마이크.m4a", "시스템.m4a"] {
            #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == Data(contentsOf: source.appendingPathComponent(name)))
        }
        #expect(try Data(contentsOf: folder.appendingPathComponent(".tracks.json")) == offsets)
        #expect(try Data(contentsOf: folder.appendingPathComponent(MeetingDocuments.minutesName)) == minutes)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("other.txt").path))
        #expect(try await f.prepare(source) == folder)
        #expect(try await f.prepare(folder) == folder)
    }

    @Test func sameNamesDifferentFormatsAndModifiedSourcesHaveSeparateEntries() async throws {
        let f = try ImportFixture(); defer { f.cleanup() }
        let first = f.external.appendingPathComponent("회의.m4a")
        let second = f.external.appendingPathComponent("회의.wav")
        try f.audio(first); try f.audio(second)
        let a = try await f.prepare(first)
        let b = try await f.prepare(second)
        #expect(a != b)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(30)], ofItemAtPath: first.path)
        let c = try await f.prepare(first)
        #expect(c != a)
        let store = RecordingStore(baseFolder: f.library)
        #expect(try await store.list().count == 3)
    }

    @Test func invalidInputAndMissingStorageLeaveNoPartialRecordings() async throws {
        let f = try ImportFixture(); defer { f.cleanup() }
        let invalid = f.external.appendingPathComponent("broken.wav")
        try Data("invalid".utf8).write(to: invalid)
        await #expect(throws: (any Error).self) { try await f.prepare(invalid) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.library.path).isEmpty)
        await #expect(throws: (any Error).self) { try await f.prepare(f.external) }
        let valid = f.external.appendingPathComponent("valid.m4a")
        try f.audio(valid)
        let missing = f.root.appendingPathComponent("missing-volume")
        await #expect(throws: (any Error).self) {
            try await RecordingImport.prepare(valid, in: missing, managedFolders: [])
        }
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test @MainActor func retranscriptionAfterTrimmingKeepsSpeakerPlaybackAligned() async throws {
        let f = try ImportFixture(); defer { f.cleanup() }
        let source = f.external.appendingPathComponent("편집할 회의.m4a")
        try f.audio(source)
        let folder = try await f.prepare(source)
        let store = RecordingStore(baseFolder: f.library)
        let item = try RecordingStore.recording(in: folder)
        let trimmed = try await store.trim(item, start: 0.3, end: 0.9, includingTracks: false)
        let document = TranscriptDocument(title: trimmed.title,
            segments: [.init(start: 0.1, end: 0.4, speaker: "화자1", text: "남긴 구간")])
        _ = try MeetingDocuments.saveTranscript(document, in: folder, offset: trimmed.mainOffset)
        let loaded = try MeetingDocuments.load(in: folder, title: trimmed.title)
        #expect(abs(loaded.segments[0].start - 0.4) < 0.001)
        let library = RecordingLibrary(baseFolder: f.library, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        library.playSample(loaded.segments[0])
        #expect(abs(try #require(library.speakerSample?.start) - 0.1) < 0.001)
        library.pause()
    }
}

extension RecordingImportTests {
    @Test(arguments: [false, true])
    func selectingExternalOriginalPreservesEditedCopy(includingTracks: Bool) async throws {
        let f = try ImportFixture()
        defer { f.cleanup() }
        let source = f.external.appendingPathComponent("원본.m4a")
        try f.audio(source)
        let first = try await f.prepare(source)
        let store = RecordingStore(baseFolder: f.library)
        let edited = try await store.trim(RecordingStore.recording(in: first), start: 0, end: 0.4, includingTracks: includingTracks)
        _ = try MeetingDocuments.saveTranscript(.init(title: "전사", segments: []), in: first)
        #expect(try !RecordingStore.recording(in: first).transcriptOutdated)
        let second = try await f.prepare(source)
        #expect(first != second)
        #expect(try await f.prepare(source) == second)
        #expect(try await f.prepare(first) == first)
        #expect(abs(try await RecordingStore.duration(edited.audio) - 0.4) < 0.06)
        #expect(abs(try await RecordingStore.duration(RecordingStore.recording(in: second).audio) - 1) < 0.06)
        #expect(try await store.list().count == 2)
    }
}

extension RecordingImportTests {
    @Test func originalImportFollowsRenameUntilEdited() async throws {
        let f = try ImportFixture()
        defer { f.cleanup() }
        let source = f.external.appendingPathComponent("원음.m4a")
        try f.audio(source)
        let destination = try await f.prepare(source)
        let store = RecordingStore(baseFolder: f.library)
        let renamed = try await store.rename(RecordingStore.recording(in: destination), to: "정리한 녹음")
        #expect(try await f.prepare(source) == renamed.folder)
        #expect(try await store.list().count == 1)
        _ = try await store.trim(renamed, start: 0.2, end: 0.85, includingTracks: false)
        #expect(try await f.prepare(source) == destination)
        #expect(try await store.list().count == 2)
    }
}
