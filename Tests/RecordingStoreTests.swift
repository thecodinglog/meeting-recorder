import AVFoundation
import Combine
import Testing
@testable import MeetingRecorder

private struct RecordingFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("RecordingTests-\(UUID().uuidString)")
    var folder: URL { root.appendingPathComponent("2026-10-28_회의") }
    var store: RecordingStore { RecordingStore(baseFolder: root) }
    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.audio(folder.appendingPathComponent("전체.m4a"), seconds: 4)
        try Self.audio(folder.appendingPathComponent("시스템.m4a"), seconds: 3.5)
        try Self.audio(folder.appendingPathComponent("마이크.m4a"), seconds: 2.8)
        try JSONEncoder().encode(["시스템.m4a": 0.5, "마이크.m4a": 1.2])
            .write(to: folder.appendingPathComponent(".tracks.json"))
        try "원본 회의록".write(to: folder.appendingPathComponent("회의록.txt"), atomically: true, encoding: .utf8)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func item() throws -> SavedRecording { try RecordingStore.recording(in: folder) }
    func offsets() throws -> [String: Double] {
        try JSONDecoder().decode([String: Double].self, from: Data(contentsOf: folder.appendingPathComponent(".tracks.json")))
    }
    static func audio(_ url: URL, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 48_000))!
        pcm.frameLength = pcm.frameCapacity
        for i in 0..<Int(pcm.frameLength) { pcm.floatChannelData![0][i] = 0.2 * sin(Float(i) * 2 * .pi * 440 / 48_000) }
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                                             AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                                                             AVEncoderBitRateKey: 96_000])
        try file.write(from: pcm)
    }
}

struct RecordingStoreTests {
    @Test @MainActor func memoryPressureReleasesAnalysisWithoutDroppingSelectionOrPlaybackPosition() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        let original = try #require(library.selected)
        library.seek(to: 1.2)
        library.requestWaveform()
        library.setMemoryPressure(true)
        library.requestWaveform()
        #expect(library.underMemoryPressure && !library.isLoadingWaveform && library.waveform.isEmpty)
        #expect(!library.canRestoreBackup)
        #expect(library.selected == original && library.position == 1.2)
        library.setMemoryPressure(false)
        for _ in 0..<150 where library.isLoadingWaveform { try await Task.sleep(for: .milliseconds(20)) }
        #expect(library.waveform.count == 900)
        #expect(library.canRestoreBackup)
        library.hideWaveform()
        library.setMemoryPressure(true)
        library.setMemoryPressure(false)
        #expect(library.waveform.isEmpty && !library.isLoadingWaveform)
    }

    @Test func playbackHistoryFollowsRenameButIgnoresStaleOrFinishedPositions() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let suite = "PlaybackHistoryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recording = try f.item()
        var history = PlaybackHistory(defaults: defaults)
        #expect(history.open(recording, duration: 4) == 0)
        history.update(1.75, duration: 4)
        history.close()
        let renamed = try await f.store.rename(recording, to: "이어 듣기 시험")
        var reopened = PlaybackHistory(defaults: defaults)
        #expect(reopened.open(renamed, duration: 4) == 1.75)
        reopened.update(.nan, duration: 4)
        reopened.flush()
        var edited = renamed
        edited.editID = UUID()
        #expect(reopened.open(edited, duration: 4) == 0)
        #expect(reopened.open(renamed, duration: 1.8) == 0)
        #expect(reopened.open(renamed, duration: 4) == 1.75)
        reopened.update(3.95, duration: 4)
        reopened.close()
        var finished = PlaybackHistory(defaults: defaults)
        #expect(finished.open(renamed, duration: 4) == 0)
    }

    @Test @MainActor func reopenedLibraryKeepsRangeEditsAndResetsHistoryAfterTrimming() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let suite = "PlaybackLibraryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        @MainActor func newLibrary() -> RecordingLibrary {
            RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true, resumeDefaults: defaults)
        }
        var range = RecordingRange(name: "질문", start: 0.25, end: 2.5)
        let outside = RecordingRange(name: "기타", start: 0, end: 0.75)
        do {
            let library = newLibrary()
            await library.refresh()
            library.seek(to: 1.25)
            library.pause()
            #expect(library.saveRange(range))
            #expect(library.saveRange(outside))
            library.playRange(range)
            #expect(library.repeatingRange == range)
            #expect(library.position == range.start)
            range.name = "질문과 답변"
            range.end = 2.75
            #expect(library.saveRange(range))
            #expect(!library.isPlaying && library.repeatingRange == nil)
            library.playSample(.init(start: 2, end: 2.8, speaker: "화자", text: "질문"))
            library.playRange(range)
            #expect(library.speakerSample == nil)
            library.playDiagnostic(at: 2.5)
            #expect(library.repeatingRange == nil)
            library.pause()
            library.trimStart = 0.3
            library.trimEnd = 0.8
            library.previewSelection()
            for _ in 0..<40 where library.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
            #expect(!library.isPlaying)
            #expect(abs(library.position - 0.8) < 0.15)
            library.name = "질의응답"
            await library.rename()
            library.pause()
            #expect(library.selected?.title == "질의응답")
        }
        let reopened = newLibrary()
        await reopened.refresh()
        #expect(reopened.position == 1.25)
        #expect(reopened.ranges == [outside, range])
        reopened.trimStart = 1
        reopened.trimEnd = 3
        try #require(await reopened.trim(includingTracks: false))
        #expect(reopened.position == 0)
        range.start = 0
        range.end = 1.75
        #expect(reopened.ranges == [range])
        let edited = newLibrary()
        await edited.refresh()
        #expect(edited.position == 0)
        #expect(edited.ranges == [range])
        edited.playRange(range)
        #expect(edited.saveRange(range, removing: true))
        #expect(edited.repeatingRange == nil && !edited.isPlaying)
        let folder = try #require(edited.selected?.folder)
        #expect(try RecordingRanges.read(in: folder).isEmpty)
    }

    @Test @MainActor func mutedPlaybackRepeatsAtBAndNaturalEndClearsResumePosition() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let suite = "PlaybackLoopTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false,
                                       playbackMuted: true, resumeDefaults: defaults)
        await library.refresh()
        defer { library.pause() }
        let source = try #require(library.selected)
        library.seek(to: 2.25)
        library.pause()
        library.skipSilence = true
        library.playbackRate = 1.25
        let range = RecordingRange(name: "두 번 듣기", start: 0.5, end: 1.5)
        library.playRange(range)
        // B에 도달한 뒤 A로 돌아가 재생 시계가 다시 진행하는지 확인한다.
        var firstPass = false
        var returnedToA = false
        var secondPass = false
        let observer = library.clock.$position.sink { value in
            if value >= 1 { firstPass = true }
            if firstPass && value < 0.8 { returnedToA = true }
            if returnedToA && value >= 1 { secondPass = true }
        }
        for _ in 0..<60 where !secondPass { try await Task.sleep(for: .milliseconds(100)) }
        observer.cancel()
        #expect(secondPass)
        #expect(library.isPlaying && library.repeatingRange == range)
        library.pause()
        #expect(library.repeatingRange == nil)
        #expect(library.playbackRate == 1.25 && library.skipSilence)
        var history = PlaybackHistory(defaults: defaults)
        #expect(history.open(source, duration: library.duration) == 2.25)
        library.seek(to: library.duration - 0.75)
        library.togglePlayback()
        for _ in 0..<40 where library.isPlaying { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!library.isPlaying)
        #expect(abs(library.position - library.duration) < 0.15)
        var finished = PlaybackHistory(defaults: defaults)
        #expect(finished.open(source, duration: library.duration) == 0)
    }

    @Test @MainActor func playbackControlsAndDiagnosticTimesSurviveEdits() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let quality = RecordingQuality(events: [.init(kind: .gap, microphone: true, start: 2, end: 2.6)],
                                       interruptions: 1)
        try quality.save(in: f.folder)
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        #expect(library.quality == quality)
        library.playbackRate = 1.5
        library.skipSilence = true
        library.togglePlayback()
        #expect(library.isPlaying)
        library.playDiagnostic(at: 2.5)
        #expect(library.clock.position == 0.5)
        library.pause()
        library.trimStart = 1
        library.trimEnd = 3
        #expect(await library.trim(includingTracks: false))
        #expect(library.quality == quality.clipped(from: 1, to: 3))
        #expect(library.playbackRate == 1.5)
        #expect(library.skipSilence)
    }

    @Test func metadataReadsRejectOversizedFiles() throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let file = f.folder.appendingPathComponent(".tracks.json")
        #expect(try RecordingInfo.readMetadata(file) == Data(contentsOf: file))
        try Data(count: 1_024 * 1_024 + 1).write(to: file)
        #expect(throws: RecordingError.self) { try RecordingInfo.readMetadata(file) }
    }

    @Test func transcriptionTrackUsesItsOwnFileAndTimelineOffset() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let renamed = try await f.store.rename(f.item(), to: "회의 제목")
        for (track, name, offset) in [(TranscriptionTrack.full, "회의 제목.m4a", 0.0),
                                      (.microphone, "마이크.m4a", 1.2), (.system, "시스템.m4a", 0.5)] {
            try await renamed.withTranscriptionAudio(track) { file, start in
                #expect(file.lastPathComponent == name)
                #expect(start == offset)
            }
        }
        try FileManager.default.removeItem(at: renamed.folder.appendingPathComponent("마이크.m4a"))
        #expect(TranscriptionTrack.availableTracks(in: [renamed.folder]) == [.full, .system])
        await #expect(throws: RecordingError.self) {
            try await renamed.withTranscriptionAudio(.microphone) { _, _ in }
        }
    }

    @Test func compactAudioAddsSmallerCopyWithoutChangingOriginal() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let recording = try f.item()
        let original = try Data(contentsOf: recording.audio)
        let compact = recording.folder.appendingPathComponent(RecordingStore.compactAudioName)

        #expect(try await RecordingStore.playbackMetadata(for: recording).canCreateCompactAudio)
        let sizes = try await f.store.createCompactAudio(for: recording)
        #expect(sizes.originalBytes == original.count)
        #expect(sizes.compactBytes == (try Data(contentsOf: compact).count))
        #expect(sizes.compactBytes < sizes.originalBytes)
        #expect(try Data(contentsOf: recording.audio) == original)
        #expect(abs(try await RecordingStore.duration(compact) - 4) < 0.1)
        #expect(try await !RecordingStore.playbackMetadata(for: recording).canCreateCompactAudio)
        let modified = try compact.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        _ = try await f.store.createCompactAudio(for: recording)
        #expect(try compact.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modified)
        try Data([0]).write(to: compact)
        #expect(try await RecordingStore.playbackMetadata(for: recording).canCreateCompactAudio)
    }

    @Test @MainActor func speechRecordingOmitsCompressionAndRejectsRedundantEncoding() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let recording = try f.item()
        let mixed = f.folder.appendingPathComponent("새 녹음.m4a")
        try await Mixer.mix([Track(url: recording.audio, startTime: .zero)], to: mixed)
        try FileManager.default.removeItem(at: recording.audio)
        try FileManager.default.moveItem(at: mixed, to: recording.audio)
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        #expect(library.duration > 0)
        #expect(!library.canCreateCompactAudio)
        await #expect(throws: RecordingError.self) { _ = try await f.store.createCompactAudio(for: recording) }
        #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent(RecordingStore.compactAudioName).path))
    }

    @Test func transcriptionUsesFullAudioEvenWhenCompactCopyIsSelected() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RecordingTests-\(UUID().uuidString)")
        let root = directory.resolvingSymlinksInPath().standardizedFileURL
        let folder = root.appendingPathComponent("회의", isDirectory: true)
        let full = folder.appendingPathComponent("전체.m4a")
        let track = folder.appendingPathComponent("시스템.m4a")
        let compact = folder.appendingPathComponent(RecordingStore.compactAudioName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for file in [full, track, compact] { try Data(file.lastPathComponent.utf8).write(to: file) }

        let imported = try await RecordingImport.prepare(compact, in: root, managedFolders: [root])
        #expect(imported.path == folder.path)
        let item = try RecordingStore.recording(in: imported)
        let selectedAudio = try await item.withFullAudio { $0 }
        #expect(try Data(contentsOf: selectedAudio) == Data(full.lastPathComponent.utf8))

        for file in [full, track] { try FileManager.default.removeItem(at: file) }
        #expect(throws: RecordingError.self) { try RecordingStore.recording(in: folder) }
    }

    @Test @MainActor func speakerSampleShowsIdentityTogglesAndStopsAtItsEnd() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        let first = Transcriber.Segment(start: 0.2, end: 0.7, speaker: "나", text: "첫 발화")
        let second = Transcriber.Segment(start: 1.0, end: 1.6, speaker: "상대방1", text: "다른 발화")
        library.playSample(first)
        #expect(library.speakerSample?.speaker == "나")
        #expect(library.speakerSample?.end == 0.7)
        library.playSample(first)
        #expect(library.speakerSample == nil)
        #expect(!library.isPlaying)
        // 연속 클릭에서 오래된 seek 완료가 새 화자나 정지 상태를 덮어쓰지 않아야 한다.
        library.playSample(first)
        library.playSample(second)
        #expect(library.speakerSample?.speaker == "상대방1")
        for _ in 0..<40 where library.speakerSample != nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(library.speakerSample == nil)
        #expect(!library.isPlaying)
        #expect(abs(library.position - 1.6) < 0.15)
        library.playSample(first)
        library.seek(to: 2)
        try await Task.sleep(for: .milliseconds(100))
        #expect(library.speakerSample == nil)
        #expect(!library.isPlaying)
        library.playSample(second)
        await library.select(try #require(library.selected))
        #expect(library.speakerSample == nil)
        #expect(!library.isPlaying)
    }

    @Test @MainActor func speakerSampleDoesNotPlayRemovedAudioAfterTrimming() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        library.trimStart = 1; library.trimEnd = 3
        #expect(await library.trim(includingTracks: false))
        library.playSample(.init(start: 0.2, end: 0.8, speaker: "나", text: "잘린 발화"))
        #expect(library.speakerSample == nil)
        #expect(!library.isPlaying)
        library.playSample(.init(start: 0.8, end: 1.5, speaker: "나", text: "남은 부분"))
        #expect(library.speakerSample?.start == 0)
        #expect(library.speakerSample?.end == 0.5)
        library.pause()
    }
    @Test @MainActor func transcriptListRefreshesAfterCreationAndRegenerationWithoutResettingPlayback() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        let transcript = f.folder.appendingPathComponent(MeetingDocuments.legacyTranscriptName).resolvingSymlinksInPath().standardizedFileURL
        #expect(library.transcripts.map(\.url) == [transcript])
        library.seek(to: 1.5)
        let selected = library.selected
        let previousDate = try #require(library.transcripts.first?.modifiedAt)
        try FileManager.default.setAttributes([.modificationDate: previousDate.addingTimeInterval(10)], ofItemAtPath: transcript.path)
        library.refreshTranscripts(completed: transcript)
        library.refreshTranscripts(completed: transcript)
        #expect(library.transcripts.count == 1)
        #expect(abs(try #require(library.transcripts.first?.modifiedAt).timeIntervalSince(previousDate) - 10) < 0.001)
        #expect(library.selected == selected)
        #expect(library.position == 1.5)
        library.name = "Renamed meeting"
        await library.rename()
        #expect(library.transcripts.first?.title == "Renamed meeting")
        let reopened = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await reopened.refresh()
        #expect(reopened.transcripts == library.transcripts)
        let relocated = try #require(library.transcripts.first?.url)
        #expect(relocated.deletingLastPathComponent().lastPathComponent == "Renamed meeting")
        try FileManager.default.removeItem(at: relocated)
        library.refreshTranscripts()
        #expect(library.transcripts.isEmpty)
    }

    @Test @MainActor func transcriptListIncludesCompletedExternalFilesNewestFirst() throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false)
        let older = f.root.appendingPathComponent("Older 회의록.txt")
        let newer = f.root.appendingPathComponent("Newer 회의록.txt")
        for (index, url) in [older, newer].enumerated() {
            try "Transcript".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index + 1))], ofItemAtPath: url.path)
            library.refreshTranscripts(completed: url)
        }
        #expect(library.transcripts.map(\.title) == ["Newer 회의록", "Older 회의록"])
        library.refreshTranscripts(completed: f.root)
        #expect(library.transcripts.count == 2)
    }

    @Test @MainActor func saveLocationPersistsAndUnavailableDiskDoesNotRecreateFolder() throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let suite = "RecordingStorageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = RecordingStorage(defaults: defaults)
        try storage.use(f.root)
        let restored = RecordingStorage(defaults: defaults)
        #expect(restored.folder == f.root.resolvingSymlinksInPath().standardizedFileURL)
        // 폴더가 아직 없는 새 환경에서는 심볼릭 링크 정리 후 끝의 /가 달라질 수 있다.
        let defaultFolder = RecordingStorage.defaultFolder.resolvingSymlinksInPath().standardizedFileURL
        #expect(restored.folders.contains(defaultFolder))
        let preference = defaults.data(forKey: RecordingStorage.preferenceKey)
        #expect(throws: (any Error).self) { try restored.use(f.folder) }
        #expect(defaults.data(forKey: RecordingStorage.preferenceKey) == preference)
        f.remove()
        #expect(throws: (any Error).self) { try restored.prepareForRecording() }
        #expect(!FileManager.default.fileExists(atPath: f.root.path))
    }

    @Test @MainActor func oldAndNewLocationsStayEditableWithSeparateBackups() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let newRoot = f.root.appendingPathComponent("다른 저장 위치")
        try FileManager.default.createDirectory(at: newRoot, withIntermediateDirectories: true)
        let newRecording = newRoot.appendingPathComponent("두번째 회의")
        try FileManager.default.copyItem(at: f.folder, to: newRecording)
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh(select: f.folder)
        await library.changeStorage(to: newRoot, folders: [f.root, newRoot])
        #expect(library.items.count == 2)
        #expect(library.selected?.folder == f.folder.resolvingSymlinksInPath().standardizedFileURL)
        library.name = "이전 위치 회의"
        await library.rename()
        #expect(library.selected?.title == "이전 위치 회의")
        library.trimStart = 0.5; library.trimEnd = 2.5
        let oldSuccess = await library.trim(includingTracks: false)
        #expect(oldSuccess)
        let newItem = try #require(library.items.first { $0.folder == newRecording.resolvingSymlinksInPath().standardizedFileURL })
        await library.select(newItem)
        library.trimStart = 1; library.trimEnd = 3
        let newSuccess = await library.trim(includingTracks: true)
        #expect(newSuccess)
        for root in [f.root, newRoot] {
            let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("백업").path)
            #expect(names.filter { $0.hasSuffix(".zip") }.count == 1)
        }
        library.hideWaveform()
    }

    @Test func waveformUsesRealSamplesAndSupportsCancellation() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let peaks = try await RecordingWaveform.load(f.folder.appendingPathComponent("전체.m4a"), duration: 4, bins: 64)
        #expect(peaks.count == 64)
        #expect(peaks.filter { $0 > 0.1 }.count > 50)
        #expect(peaks.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
        let job = Task { try await RecordingWaveform.load(f.folder.appendingPathComponent("전체.m4a"), duration: 4) }
        job.cancel()
        await #expect(throws: CancellationError.self) { _ = try await job.value }
    }

    @Test func trimHandlesClampToTimelineAndCannotCross() {
        #expect(TrimTimelineMath.time(at: 14, width: 1_028, duration: 50) == 0)
        #expect(TrimTimelineMath.time(at: 1_014, width: 1_028, duration: 50) == 50)
        #expect(TrimTimelineMath.time(at: -400, width: 1_028, duration: 50) == 0)
        #expect(TrimTimelineMath.time(at: 9_000, width: 1_028, duration: 50) == 50)
        #expect(TrimTimelineMath.time(at: 514, width: 1_028, duration: 50) == 25)
        #expect(abs(TrimTimelineMath.start(25, end: 20, duration: 50) - 19.9) < 0.001)
        #expect(abs(TrimTimelineMath.end(5, start: 10, duration: 50) - 10.1) < 0.001)
        #expect(TrimTimelineMath.start(-2, end: 20, duration: 50) == 0)
        #expect(TrimTimelineMath.end(90, start: 20, duration: 50) == 50)
    }

    @Test @MainActor func playerSupportsPlaybackScrubbingAndRangePreview() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        #expect(library.selected != nil)
        #expect(library.duration > 3.9)
        library.seek(to: 1)
        library.togglePlayback()
        // Bluetooth 출력의 첫 재생 준비도 기다린다. 재생 시계가 실제로 진행해야 한다.
        for _ in 0..<30 where library.position <= 1.2 {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(library.position > 1.2)
        library.scrubbingChanged(true)
        library.scrub(to: 2.5)
        library.scrubbingChanged(false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(library.position >= 2.5 && library.position < 3.5)
        library.pause()
        #expect(!library.isPlaying)
        library.trimStart = 0.4; library.trimEnd = 0.8
        library.previewSelection()
        library.scrubbingChanged(true)
        library.scrub(to: 0.6)
        library.scrubbingChanged(false)
        try await Task.sleep(for: .seconds(1))
        #expect(!library.isPlaying)
        #expect(abs(library.position - 0.8) < 0.15)
        library.pause()
    }

    @Test func trimTogetherRespectsOffsetsAndPreservesCompleteOriginalInZIP() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let extraDocuments = MeetingDocuments.derivedNames.filter { $0 != MeetingDocuments.legacyTranscriptName }
        for name in extraDocuments { try Data("derived document".utf8).write(to: f.folder.appendingPathComponent(name)) }
        let before = try Data(contentsOf: f.folder.appendingPathComponent("전체.m4a"))
        let item = try await f.store.trim(f.item(), start: 1, end: 3, includingTracks: true)
        #expect(abs(try await RecordingStore.duration(item.audio) - 2) < 0.07)
        #expect(abs(try await RecordingStore.duration(f.folder.appendingPathComponent("시스템.m4a")) - 2) < 0.07)
        #expect(abs(try await RecordingStore.duration(f.folder.appendingPathComponent("마이크.m4a")) - 1.8) < 0.07)
        let offsets = try f.offsets()
        #expect(abs(offsets["시스템.m4a"]! - 0) < 0.001)
        #expect(abs(offsets["마이크.m4a"]! - 0.2) < 0.001)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent("회의록.txt").path))
        #expect(item.transcriptOutdated)
        let backup = f.root.appendingPathComponent("백업")
        let zip = try #require(FileManager.default.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "zip" })
        let restore = f.root.appendingPathComponent("복원")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zip.path, restore.path]
        try process.run(); process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let restored = restore.appendingPathComponent(f.folder.lastPathComponent)
        #expect(try Data(contentsOf: restored.appendingPathComponent("전체.m4a")) == before)
        #expect(try String(contentsOf: restored.appendingPathComponent("회의록.txt"), encoding: .utf8) == "원본 회의록")
        for name in extraDocuments {
            #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent(name).path))
            #expect(try Data(contentsOf: restored.appendingPathComponent(name)) == Data("derived document".utf8))
        }
    }

    @Test func repeatedMainOnlyEditsKeepTracksUntilLaterJointTrim() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let microphone = f.folder.appendingPathComponent("마이크.m4a")
        let original = try Data(contentsOf: microphone)
        let store = f.store
        var item = try await store.trim(f.item(), start: 1, end: 4, includingTracks: false)
        #expect(item.mainOffset == 1)
        item = try await store.trim(item, start: 0.5, end: 2.5, includingTracks: false)
        #expect(item.mainOffset == 1.5)
        #expect(try Data(contentsOf: microphone) == original)
        #expect(try f.offsets()["마이크.m4a"] == 1.2)
        item = try await store.trim(item, start: 0.3, end: 1.3, includingTracks: true)
        #expect(item.mainOffset == 0)
        #expect(try f.offsets()["마이크.m4a"] == 0)
        #expect(abs(try await RecordingStore.duration(microphone) - 1) < 0.07)
    }

    @Test func noOverlapRemovesTrackOnlyAfterBackup() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        _ = try await f.store.trim(f.item(), start: 0, end: 0.4, includingTracks: true)
        #expect(try f.offsets().isEmpty)
        for name in RecordingStore.trackNames { #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent(name).path)) }
        let files = try FileManager.default.contentsOfDirectory(atPath: f.root.appendingPathComponent("백업").path)
        #expect(files.contains { $0.hasSuffix(".zip") })
    }

    @Test func failedBackupLeavesEveryOriginalByteUnchanged() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let source = f.folder.appendingPathComponent("전체.m4a")
        let original = try Data(contentsOf: source)
        try Data([1]).write(to: f.root.appendingPathComponent("백업"))
        await #expect(throws: (any Error).self) {
            _ = try await f.store.trim(f.item(), start: 1, end: 2, includingTracks: true)
        }
        #expect(try Data(contentsOf: source) == original)
        #expect(try String(contentsOf: f.folder.appendingPathComponent("회의록.txt"), encoding: .utf8) == "원본 회의록")
    }

    @Test func renameChangesActualAudioFileAndSurvivesReload() async throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let store = f.store
        let item = try await store.rename(f.item(), to: "신사업 기획 회의.m4a")
        #expect(item.title == "신사업 기획 회의")
        #expect(item.audio.lastPathComponent == "신사업 기획 회의.m4a")
        #expect(item.folder.lastPathComponent == item.title)
        #expect(!FileManager.default.fileExists(atPath: f.folder.path))
        #expect(FileManager.default.fileExists(atPath: item.audio.path))
        #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent("전체.m4a").path))
        let reloaded = try await store.list().first
        #expect(reloaded == item)
        #expect(FileManager.default.fileExists(atPath: item.folder.appendingPathComponent("마이크.m4a").path))
        for invalid in ["../바깥", "", "시스템", "마이크", "bad/name", ".숨김", "백업", "용량 줄인 버전"] {
            await #expect(throws: (any Error).self) { _ = try await store.rename(item, to: invalid) }
        }
        #expect(try await store.list().first == item)
    }

    @Test func thirtyDayRetentionUsesManifestDateAndIgnoresUnownedFiles() throws {
        let f = try RecordingFixture(); defer { f.remove() }
        let backups = RecordingBackups(folder: f.root.appendingPathComponent("백업"))
        let now = Date()
        let old = try backups.create(for: f.folder, now: now.addingTimeInterval(-30 * 86_400))
        let recent = try backups.create(for: f.folder, now: now.addingTimeInterval(-29 * 86_400))
        let unrelated = backups.folder.appendingPathComponent("개인백업.zip")
        try Data([1, 2, 3]).write(to: unrelated)
        // 파일을 열어 날짜가 갱신되어도 보관 기간은 백업 생성 시각 기준이다.
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: old.path)
        #expect(try backups.removeExpired(now: now) == 1)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(try backups.removeExpired(now: now) == 0)
    }
}

extension RecordingStoreTests {
    @Test(arguments: [false, true])
    func trimmingArchivesPreviousDocumentsAndShareCopy(includingTracks: Bool) async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let recording = try f.item()
        // 짧은 AAC는 파일 헤더 크기가 절감량보다 클 수 있다.
        try FileManager.default.removeItem(at: recording.audio)
        try RecordingFixture.audio(recording.audio, seconds: 12)
        let compact = f.folder.appendingPathComponent(RecordingStore.compactAudioName)
        _ = try await f.store.createCompactAudio(for: recording)
        let old = try Data(contentsOf: compact)
        let document = TranscriptDocument(title: "회의", segments: [
            .init(start: 0.1, end: 0.9, speaker: "화자", text: "삭제 구간"),
            .init(start: 1.1, end: 2.1, speaker: "화자", text: "남긴 구간")
        ], track: .full)
        _ = try MeetingDocuments.saveTranscript(document, in: f.folder)
        let range = RecordingRange(name: "일정 논의", start: 0.5, end: 3.5)
        _ = try RecordingRanges.updating(range, in: f.folder, duration: 12)
        let item = try await f.store.trim(recording, start: 1, end: 10, includingTracks: includingTracks)
        let clipped = RecordingRange(id: range.id, name: range.name, start: 0, end: 2.5)
        #expect(try RecordingRanges.read(in: item.folder) == [clipped])
        #expect(item.transcriptOutdated)
        #expect(!FileManager.default.fileExists(atPath: compact.path))
        #expect(MeetingDocuments.transcriptURL(in: f.folder) == nil)
        #expect(throws: RecordingError.self) { try MeetingDocuments.load(in: f.folder, title: item.title) }
        try await item.withTranscriptionAudio(.system) { file, offset in
            let length = try await RecordingStore.duration(file)
            #expect(abs(length - 3) < 0.07)
            #expect(offset == (includingTracks ? 0 : 1))
        }
        if !includingTracks {
            #expect(abs(try await RecordingStore.duration(f.folder.appendingPathComponent("시스템.m4a")) - 3.5) < 0.07)
        }
        let backup = f.root.appendingPathComponent("백업")
        let zip = try #require(FileManager.default.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "zip" })
        let restored = f.root.appendingPathComponent("복원")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zip.path, restored.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(try Data(contentsOf: restored.appendingPathComponent(f.folder.lastPathComponent)
            .appendingPathComponent(RecordingStore.compactAudioName)) == old)
        #expect(try RecordingRanges.read(in: restored.appendingPathComponent(f.folder.lastPathComponent)) == [range])
        _ = try await f.store.createCompactAudio(for: item)
        #expect(abs(try await RecordingStore.duration(compact) - 9) < 0.1)
    }

    @Test func pendingJournalBlocksEdits() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let journal = f.folder.appendingPathComponent(RecordingJournal.directoryName)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        let item = try f.item()
        await #expect(throws: RecordingError.self) {
            _ = try await f.store.trim(item, start: 1, end: 3, includingTracks: true)
        }
        await #expect(throws: RecordingError.self) { _ = try await f.store.rename(item, to: "제목") }
        #expect(abs(try await RecordingStore.duration(item.audio) - 4) < 0.05)
        #expect(RecordingRecovery.isPending(in: f.folder))
    }
}

extension RecordingStoreTests {
    @Test func renameChecksFolderAndFileConflictsAndRollsBack() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let store = f.store
        let original = try f.item()
        let other = f.root.appendingPathComponent("계약 회의")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let collision = f.folder.appendingPathComponent("일정.m4a")
        try Data([5, 7]).write(to: collision)
        for name in ["계약 회의", "일정"] {
            await #expect(throws: RecordingError.self) { try await store.rename(original, to: name) }
        }
        #expect(try Data(contentsOf: collision) == Data([5, 7]))
        #expect(try f.item() == original)
        let renamed = try await store.rename(original, to: "Plan")
        let changedCase = try await store.rename(renamed, to: "PLAN")
        #expect(changedCase.folder.lastPathComponent == "PLAN")
        #expect(changedCase.audio.lastPathComponent == "PLAN.m4a")
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).contains("PLAN"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: changedCase.folder.path).contains("PLAN.m4a"))
    }

    @Test @MainActor func multipleSelectionTrashPreflightsAllFoldersAndClearsPlayback() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let fm = FileManager.default
        let second = f.root.appendingPathComponent("두번째")
        let trash = f.root.appendingPathComponent(".테스트휴지통")
        try fm.createDirectory(at: trash, withIntermediateDirectories: false)
        try fm.copyItem(at: f.folder, to: second)
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        let items = library.items
        #expect(items.count == 2)
        var events = Set<URL>()
        library.onRemove = { events.insert($0.folder) }
        let move: @Sendable (URL) throws -> Void = { location in
            try FileManager.default.moveItem(at: location, to: trash.appendingPathComponent(location.lastPathComponent))
        }
        let blocked = try #require(items.last)
        library.canModifyRecording = { $0 != blocked.folder }
        #expect(await library.moveToTrash(items, move: move).isEmpty)
        library.canModifyRecording = nil
        let journal = blocked.folder.appendingPathComponent(RecordingJournal.directoryName)
        try fm.createDirectory(at: journal, withIntermediateDirectories: false)
        #expect(await library.moveToTrash(items, move: move).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: trash.path).isEmpty)
        try fm.removeItem(at: journal)
        #expect(await library.moveToTrash(items, move: move).count == 2)
        #expect(events == Set(items.map(\.folder)))
        #expect(library.items.isEmpty)
        #expect(library.transcripts.isEmpty)
        #expect(library.selected == nil)
        #expect(library.duration == 0)
        #expect(!library.isBusy)
        #expect(try fm.contentsOfDirectory(atPath: trash.path).count == 2)
        for item in items {
            let moved = trash.appendingPathComponent(item.folder.lastPathComponent)
            #expect(try String(contentsOf: moved.appendingPathComponent("회의록.txt"), encoding: .utf8) == "원본 회의록")
        }
    }

    @Test @MainActor func trashFailureAndStaleFolderSelectionKeepOriginal() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        let old = try #require(library.selected)
        let moved = await library.moveToTrash([old]) { _ in throw CocoaError(.fileWriteNoPermission) }
        #expect(moved.isEmpty)
        #expect(library.selected == old)
        #expect(library.duration > 0)
        let previous = f.root.appendingPathComponent(".old")
        try FileManager.default.moveItem(at: old.folder, to: previous)
        try FileManager.default.copyItem(at: previous, to: old.folder)
        let stale = await library.moveToTrash([old]) { _ in Issue.record("교체된 폴더를 이동하려고 했습니다.") }
        #expect(stale.isEmpty)
        #expect(FileManager.default.fileExists(atPath: old.audio.path))
        #expect(library.selected?.folderNumber != old.folderNumber)
    }

    @Test @MainActor func bookmarksPersistAcrossRenameAndBothTrimModes() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let bookmarks = RecordingBookmarks()
        bookmarks.begin(folder: f.folder, useShortcut: false)
        bookmarks.add(elapsed: 3)
        bookmarks.note = "결정 사항"
        bookmarks.add(elapsed: 12)
        bookmarks.end()
        bookmarks.add(elapsed: 13)
        #expect(try RecordingBookmarks.read(in: f.folder).map(\.time) == [0, 2])
        let store = f.store
        let renamed = try await store.rename(f.item(), to: "책갈피 회의")
        let cut = try await store.trim(renamed, start: 1, end: 3.75, includingTracks: false)
        #expect(try RecordingBookmarks.read(in: cut.folder).map(\.time) == [1])
        #expect(RecordingBookmarks.prompt(in: cut.folder) == "[00:00:02] 결정 사항")
        let cutAgain = try await store.trim(cut, start: 0.5, end: 2.1, includingTracks: true)
        #expect(try RecordingBookmarks.read(in: cutAgain.folder).map(\.time) == [0.5])
        #expect(RecordingBookmarks.prompt(in: cutAgain.folder) == "[00:00:00] 결정 사항")
    }
}

extension RecordingStoreTests {
    @Test @MainActor func existingTitleCanBeAppliedToLegacyFolder() async throws {
        let f = try RecordingFixture()
        defer { f.remove() }
        let previous = try f.item()
        let oldName = "기존 녹음"
        let file = f.folder.appendingPathComponent("\(oldName).m4a")
        try FileManager.default.moveItem(at: previous.audio, to: file)
        let info = RecordingInfo(title: oldName, audioFile: file.lastPathComponent, createdAt: previous.createdAt)
        try JSONEncoder().encode(info).write(to: f.folder.appendingPathComponent(RecordingInfo.fileName))
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        #expect(library.canApplyName)
        await library.rename()
        #expect(library.selected?.folder.lastPathComponent == oldName)
        #expect(library.selected?.audio.lastPathComponent == file.lastPathComponent)
        #expect(!library.canApplyName)
    }

    /// 명시적으로 요청한 로컬 점검에서만 임시 녹음 폴더를 Finder 휴지통으로 옮겼다가 꺼낸다.
    @Test func syntheticFinderTrashProbe() async throws {
        guard ProcessInfo.processInfo.environment["MR_TRASH_PROBE"] == "1" else { return }
        let f = try RecordingFixture()
        defer { f.remove() }
        let store = f.store
        let item = try await store.rename(f.item(), to: "MeetingRecorder-Test-\(UUID().uuidString)")
        let restored = f.root.appendingPathComponent(".restored")
        let original = try Data(contentsOf: item.audio)
        try await store.trash(item) { folder in
            var result: NSURL?
            try FileManager.default.trashItem(at: folder, resultingItemURL: &result)
            let output = try #require(result as URL?)
            try FileManager.default.moveItem(at: output, to: restored)
        }
        #expect(!FileManager.default.fileExists(atPath: item.folder.path))
        #expect(try Data(contentsOf: restored.appendingPathComponent(item.audio.lastPathComponent)) == original)
        #expect(try String(contentsOf: restored.appendingPathComponent("회의록.txt"), encoding: .utf8) == "원본 회의록")
    }
}
