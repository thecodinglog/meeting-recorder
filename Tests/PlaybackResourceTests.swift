import AVFoundation
import Testing
@testable import MeetingRecorder

struct PlaybackResourceTests {
    @Test @MainActor func memoEditsUpdateSearchWithoutRebuildingPlaybackCues() {
        let folder = URL(fileURLWithPath: "/선택", isDirectory: true)
        let library = RecordingLibrary(baseFolder: folder, automaticMaintenance: false)
        let previous = library.documentRevision
        library.memoDidChange(in: folder)
        #expect(library.documentChanges(since: previous) == [folder])
        #expect(library.documentChanges(since: previous, includingMemos: false) == [])
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recording: SavedRecording
        var cache: WaveformCache { WaveformCache(directory: root.appendingPathComponent("cache", isDirectory: true)) }

        init() throws {
            let folder = root.appendingPathComponent("비공개 회의", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let audio = folder.appendingPathComponent("전체.caf")
            recording = SavedRecording(folder: folder, title: "비공개 회의", audio: audio, createdAt: Date(),
                                       mainOffset: 0, transcriptOutdated: false)
        }

        func files() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: cache.directory, includingPropertiesForKeys: nil)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func otherTwentyDocumentsDoNotInvalidateTenThousandUtterances() async throws {
        let selected = URL(fileURLWithPath: "/회의/선택")
        let segments = (0..<10_000).map { i in
            Transcriber.Segment(start: Double(i), end: Double(i + 1), speaker: i.isMultiple(of: 2) ? "민수" : "지영",
                                text: i == 3_000 ? "시제품" : "확인")
        }
        func input(_ revision: UUID, duration: Double = 10_000, offset: Double = 0,
                   edit: UUID? = nil, minutes: URL? = nil) -> TranscriptPlaybackInput {
            TranscriptPlaybackInput(revision: revision, folder: selected, editID: edit, offset: offset,
                                    duration: duration, minutes: minutes)
        }
        var previous = input(UUID())
        var index = try TranscriptPlayback(segments: segments, offset: 0, duration: previous.duration)
        let initialID = index.id
        let filtered = try await index.filtered(query: "시제품", speaker: "민수", names: [:])
        var reloads = 0
        for i in 0..<20 {
            let next = input(UUID())
            if next.needsReload(from: previous, changedFolders: [URL(fileURLWithPath: "/회의/다른\(i)")]) {
                reloads += 1
                index = try TranscriptPlayback(segments: segments, offset: next.offset, duration: next.duration)
            }
            previous = next
        }
        #expect(reloads == 0)
        #expect(index.id == initialID)
        #expect(index.cues.count == 10_000)
        #expect(filtered.map(\.id) == [3_000])
        let current = input(UUID())
        #expect(current.needsReload(from: previous, changedFolders: [selected]))
        #expect(current.needsReload(from: previous, changedFolders: nil))
        #expect(!current.needsReload(from: current, changedFolders: []))
        #expect(input(current.revision, duration: 100).needsReload(from: current, changedFolders: []))
        #expect(input(current.revision, offset: 2).needsReload(from: current, changedFolders: []))
        #expect(input(current.revision, edit: UUID()).needsReload(from: current, changedFolders: []))
        #expect(input(current.revision, minutes: selected.appendingPathComponent("회의록.md"))
            .needsReload(from: current, changedFolders: []))
    }

    @Test func reopeningUsesStoredWaveformAndSilenceWithoutDecodingOrRewriting() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: f.recording.audio, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000))
            buffer.frameLength = buffer.frameCapacity
            for i in 0..<80_000 { buffer.floatChannelData![0][i] = (16_000..<64_000).contains(i) ? 0 : 0.25 }
            try file.write(from: buffer)
        }
        let first = try await RecordingWaveform.analyze(f.recording, duration: 5, cache: f.cache)
        #expect(abs(first.silence.longSilenceSeconds - 3) < 0.03)
        let file = try #require(f.files().first)
        let stamp = try #require(RecordingSpace.File(file))
        let bytes = try Data(contentsOf: file)
        #expect(bytes.count < 4_096)
        #expect(bytes.range(of: Data(f.recording.title.utf8)) == nil)
        #expect(bytes.range(of: Data(f.recording.audio.path.utf8)) == nil)
        let reopened = try await f.cache.resolve(f.recording, duration: 5, bins: 900) {
            throw RecordingError.invalid("같은 녹음을 다시 분석했습니다.")
        }
        #expect(RecordingSpace.File(file) == stamp)
        #expect(reopened.peaks == first.peaks)
        #expect(reopened.silence.ranges == first.silence.ranges)
        let target = try #require(reopened.silence.target(at: 2))
        #expect(abs(target - 3.75) < 0.03)
    }

    @Test func editsDurationAndReplacementInvalidateStoredAnalysis() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try Data([1, 2, 3]).write(to: f.recording.audio)
        var analyses = 0
        func run(_ item: SavedRecording, duration: Double = 3, bins: Int = 4) async throws {
            _ = try await f.cache.resolve(item, duration: duration, bins: bins) {
                analyses += 1
                return .init(peaks: Array(repeating: 0.25, count: bins))
            }
        }
        try await run(f.recording)
        try Data("발화 수정".utf8).write(to: f.recording.folder.appendingPathComponent(MeetingDocuments.transcriptName))
        try await run(f.recording)
        #expect(analyses == 1)
        var edited = f.recording
        edited.editID = UUID()
        try await run(edited)
        try await run(edited, duration: 2)
        try await run(edited, duration: 2, bins: 6)
        #expect(analyses == 4)
        let initialStamp = try #require(RecordingSpace.File(f.recording.audio))
        try Data([4, 5, 6]).write(to: f.recording.audio, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: initialStamp.modified], ofItemAtPath: f.recording.audio.path)
        try await run(edited, duration: 2, bins: 6)
        #expect(analyses == 5)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: f.recording.audio.path)
        try await run(edited, duration: 2, bins: 6)
        #expect(analyses == 6)
    }

    @Test func damagedEntriesAreRebuiltAndLinksAreNotFollowed() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try Data([1, 2, 3]).write(to: f.recording.audio)
        var analyses = 0
        func run() async throws {
            _ = try await f.cache.resolve(f.recording, duration: 3, bins: 1) {
                analyses += 1
                return .init(peaks: [0.7])
            }
        }
        try await run()
        let file = try #require(f.files().first)
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count - 1] ^= 1
        try bytes.write(to: file)
        try await run()
        #expect(analyses == 2)
        try Data(count: WaveformCache.byteLimit + 1).write(to: file)
        try await run()
        #expect(analyses == 3)
        let other = f.root.appendingPathComponent("보호할 파일")
        try FileManager.default.moveItem(at: file, to: other)
        let original = try Data(contentsOf: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        try await run()
        #expect(analyses == 4)
        #expect(try Data(contentsOf: other) == original)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: file.path) == other.path)
    }

    @Test func sourceChangedDuringAnalysisDoesNotPublishStaleResults() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try Data([1]).write(to: f.recording.audio)
        await #expect(throws: CancellationError.self) {
            _ = try await f.cache.resolve(f.recording, duration: 3, bins: 1) {
                try Data([2, 3]).write(to: f.recording.audio, options: .atomic)
                return .init(peaks: [0.5])
            }
        }
        #expect(!FileManager.default.fileExists(atPath: f.cache.directory.path))
    }

    @Test func cacheHasFixedCapacityAndCollisionsNeverReuseOtherKeys() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try Data([1]).write(to: f.recording.audio)
        var analyses = 0
        for step in 1...257 {
            let expected = Float(step) / 257
            let result = try await f.cache.resolve(f.recording, duration: Double(step), bins: 1) {
                analyses += 1
                return .init(peaks: [expected])
            }
            #expect(result.peaks == [expected])
        }
        #expect(analyses == 257)
        let files = try f.files()
        #expect(!files.isEmpty && files.count <= 256)
        #expect(files.allSatisfy { (RecordingSpace.File($0)?.bytes ?? .max) <= WaveformCache.byteLimit })
    }
}
