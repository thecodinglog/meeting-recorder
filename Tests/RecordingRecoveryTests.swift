import AVFoundation
import Testing
@testable import MeetingRecorder

private struct RecoveryFixture {
    let root: URL
    let folder: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-test-" + UUID().uuidString)
        folder = root.appendingPathComponent("회의")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
    var journal: URL { folder.appendingPathComponent(RecordingJournal.directoryName) }
    func sample(channels: AVAudioChannelCount = 2, time: Double = 100, seconds: Double = 0.1) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels)!
        let frames = AVAudioFrameCount(seconds * 48_000)
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        pcm.frameLength = frames
        for channel in 0..<Int(channels) {
            for frame in 0..<Int(frames) {
                pcm.floatChannelData![channel][frame] = (channel == 0 ? 0.3 : -0.2)
            }
        }
        return try AudioSamples.copy(pcm.audioBufferList, format: format, frames: Int(frames),
                                     time: CMTime(seconds: time, preferredTimescale: 1_000_000))
    }
    func writeBoth() throws {
        let writer = try RecordingJournal(folder: folder)
        for i in 0..<10 {
            try writer.append(sample(time: 100 + Double(i) * 0.1), microphone: false)
            try writer.append(sample(channels: 1, time: 100.25 + Double(i) * 0.1), microphone: true)
        }
        // finish/complete를 호출하지 않고 소유자를 놓는다. M4A는 아직 존재하지 않는다.
    }
}

struct RecordingRecoveryTests {
    @Test func initialJournalFailureIsReportedBeforeRecordingStarts() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        // 폴더를 만들 수 없는 저장 위치를 재현한다.
        try Data([1]).write(to: fixture.journal)
        let sink = AudioSink(folder: fixture.folder)
        let sample = try fixture.sample()
        sink.queue.sync { sink.append(sample, microphone: false) }
        #expect(throws: (any Error).self) { try sink.checkInputFailure() }
        let result = await sink.finish()
        #expect(!result.errors.isEmpty)
        #expect(result.tracks.isEmpty)
    }

    @Test func unfinishedTracksRecoverWithOffsetsAndPlayableMix() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        try fixture.writeBoth()
        let result = await RecordingRecovery.recover(in: [fixture.root])
        #expect(result.errors.isEmpty)
        #expect(result.folders.map { $0.resolvingSymlinksInPath().path } == [fixture.folder.resolvingSymlinksInPath().path])
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        for name in ["시스템", "마이크", "전체"] {
            let file = try AVAudioFile(forReading: fixture.folder.appendingPathComponent(name + ".m4a"))
            // 24kHz 모노로 저장한다. 1초 분량이면 24,000프레임 안팎이다.
            #expect(file.fileFormat.sampleRate == 24_000)
            #expect(file.fileFormat.channelCount == 1)
            #expect(file.length >= 23_500)
            let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800)!
            try file.read(into: pcm)
            // 시스템 소리는 좌 0.3, 우 -0.2를 모노로 합치므로 0.05 안팎이 된다.
            #expect((0..<Int(pcm.frameLength)).map { abs(pcm.floatChannelData![0][$0]) }.max()! > 0.03)
        }
        let offsets = try JSONDecoder().decode([String: Double].self,
            from: Data(contentsOf: fixture.folder.appendingPathComponent(".tracks.json")))
        #expect(abs(offsets["마이크.m4a"]! - 0.25) < 0.001)
        #expect(offsets["시스템.m4a"] == 0)
        let duration = try await RecordingStore.duration(fixture.folder.appendingPathComponent("전체.m4a"))
        #expect(duration >= 1.24 && duration < 1.4)
        let again = await RecordingRecovery.recover(in: [fixture.root])
        #expect(again.folders.isEmpty)
        #expect(again.errors.isEmpty)
    }

    @Test func activeRecordingIsSkipped() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        let writer = try RecordingJournal(folder: fixture.folder)
        try writer.append(fixture.sample(), microphone: false)
        let result = await RecordingRecovery.recover(in: [fixture.root])
        #expect(result.folders.isEmpty)
        #expect(result.errors.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.journal.path))
        withExtendedLifetime(writer) {}
    }

    @Test func partialLastHeaderOrPayloadKeepsAllEarlierFrames() throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        do {
            let writer = try RecordingJournal(folder: fixture.folder)
            try writer.append(fixture.sample(), microphone: false)
            try writer.append(fixture.sample(time: 100.1), microphone: false)
        }
        let source = fixture.journal.appendingPathComponent("시스템.pcm")
        let data = try Data(contentsOf: source)
        let recordSize = data.count / 2
        for tail in [0, 1, 19, 20, recordSize - 1] {
            try data.prefix(recordSize + tail).write(to: source)
            let output = fixture.root.appendingPathComponent("truncated-\(tail).caf")
            let start = try RecordingRecovery.decode(source: source, to: output, channels: 2)
            #expect(start?.seconds == 100)
            let file = try AVAudioFile(forReading: output)
            #expect(file.length == 4_800)
            let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800)!
            try file.read(into: pcm)
            #expect(abs(pcm.floatChannelData![0][0] - 0.3) < 0.001)
            #expect(abs(pcm.floatChannelData![1][0] + 0.2) < 0.001)
        }
    }

    @Test func interruptedExportIsRetriedWithoutDuplicatingAudio() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        try fixture.writeBoth()
        let stage = fixture.journal.appendingPathComponent("export")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: stage.appendingPathComponent("시스템.caf"))
        try Data([0]).write(to: fixture.folder.appendingPathComponent("전체.m4a"))
        #expect(try await RecordingRecovery.recover(folder: fixture.folder))
        let duration = try await RecordingStore.duration(fixture.folder.appendingPathComponent("시스템.m4a"))
        #expect(duration >= 0.99 && duration < 1.1)
    }

    @Test func corruptInputIsRetainedForRetry() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        try fixture.writeBoth()
        let source = fixture.journal.appendingPathComponent("시스템.pcm")
        var data = try Data(contentsOf: source)
        data[0] = 0
        try data.write(to: source)
        let result = await RecordingRecovery.recover(in: [fixture.root])
        #expect(result.folders.isEmpty)
        #expect(result.errors.count == 1)
        #expect(try Data(contentsOf: source) == data)
    }

    @Test func timestampGapsBecomeSilence() throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        do {
            let writer = try RecordingJournal(folder: fixture.folder)
            try writer.append(fixture.sample(), microphone: false)
            try writer.append(fixture.sample(time: 100.2), microphone: false)
        }
        let output = fixture.root.appendingPathComponent("gap.caf")
        _ = try RecordingRecovery.decode(source: fixture.journal.appendingPathComponent("시스템.pcm"),
                                         to: output, channels: 2)
        let file = try AVAudioFile(forReading: output)
        #expect(file.length == 14_400)
        file.framePosition = 4_800
        let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800)!
        try file.read(into: pcm)
        #expect((0..<4_800).allSatisfy { pcm.floatChannelData![0][$0] == 0 })
    }

    @Test func normalSaveRemovesJournalOnlyAfterMixedFileExists() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        let sink = AudioSink(folder: fixture.folder)
        let sample = try fixture.sample(seconds: 0.5)
        sink.queue.sync { sink.append(sample, microphone: false) }
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        #expect(result.tracks.count == 1)
        #expect(throws: (any Error).self) { try sink.completeRecovery(tracks: result.tracks) }
        #expect(FileManager.default.fileExists(atPath: fixture.journal.path))
        try await Mixer.mix(result.tracks, to: fixture.folder.appendingPathComponent("전체.m4a"))
        try sink.completeRecovery(tracks: result.tracks)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test func interruptedCleanupDoesNotRebuildCompletedRecording() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.clean() }
        try fixture.writeBoth()
        let completed = fixture.folder.appendingPathComponent(RecordingJournal.directoryName + "-complete")
        try FileManager.default.moveItem(at: fixture.journal, to: completed)
        let output = fixture.folder.appendingPathComponent("전체.m4a")
        let sentinel = Data("already committed".utf8)
        try sentinel.write(to: output)
        #expect(try await !RecordingRecovery.recover(folder: fixture.folder))
        #expect(try Data(contentsOf: output) == sentinel)
        #expect(!FileManager.default.fileExists(atPath: completed.path))
    }
}

extension RecordingRecoveryTests {
    @Test @MainActor func recoveringThroughLibraryUnlocksAndSelectsThePublishedRecording() async throws {
        let f = try RecoveryFixture()
        defer { f.clean() }
        try f.writeBoth()
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        let shelf = await RecoveryShelf.scan(roots: library.storageRoots)
        let entry = try #require(shelf.entries.first)
        library.beforeFolderChange = { throw RecordingError.invalid("시험 중인 편집") }
        await #expect(throws: RecordingError.self) { try await library.recover(entry, from: shelf, to: nil) }
        #expect(!library.isBusy && RecordingRecovery.isPending(in: f.folder))
        library.beforeFolderChange = nil
        let saved = try await library.recover(entry, from: shelf, to: nil)
        #expect(!library.isBusy && !library.isLoading && library.selected?.folder == saved)
        #expect(library.duration > 1.2 && library.items.count == 1)
    }

    @Test func shelfFindsAndRecoversPCMWithoutM4A() async throws {
        let f = try RecoveryFixture()
        defer { f.clean() }
        try f.writeBoth()
        let roots: Set<URL> = [f.root.resolvingSymlinksInPath().standardizedFileURL]
        #expect(try await RecordingStore(baseFolder: f.root).list().isEmpty)
        let shelf = await RecoveryShelf.scan(roots: roots)
        #expect(shelf.warnings.isEmpty)
        let entry = try #require(shelf.entries.first)
        #expect(entry.recording == nil)
        #expect(entry.bytes == 10 * (4_800 * 6 + 40))
        await #expect(throws: RecordingError.self) {
            try await shelf.perform(entry, to: nil, roots: [])
        }
        let folder = try await shelf.perform(entry, to: nil, roots: roots)
        #expect(folder.path == f.folder.resolvingSymlinksInPath().path)
        #expect(!RecordingRecovery.isPending(in: f.folder))
        #expect(await RecoveryShelf.scan(roots: roots).entries.isEmpty)
        #expect(try await RecordingStore.duration(folder.appendingPathComponent("전체.m4a")) > 1.2)
    }

    @Test func shelfRefusesLockedOrReplacedRecording() async throws {
        let f = try RecoveryFixture()
        defer { f.clean() }
        try f.writeBoth()
        let roots: Set<URL> = [f.root.resolvingSymlinksInPath().standardizedFileURL]
        let shelf = await RecoveryShelf.scan(roots: roots)
        let entry = try #require(shelf.entries.first)
        do {
            let lease = try RecordingRecoveryLease(directory: f.journal)
            await #expect(throws: RecordingError.self) { try await shelf.perform(entry, to: nil, roots: roots) }
            withExtendedLifetime(lease) {}
        }
        let source = f.journal.appendingPathComponent("시스템.pcm")
        let data = try Data(contentsOf: source)
        try data.write(to: source, options: .atomic)
        await #expect(throws: RecordingError.self) { try await shelf.perform(entry, to: nil, roots: roots) }
        #expect(try Data(contentsOf: source) == data)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appendingPathComponent("전체.m4a").path))
    }

    @Test func alternateRecoveryPreservesExistingFilesAndCleansOnlyJournal() async throws {
        let f = try RecoveryFixture()
        defer { f.clean() }
        try f.writeBoth()
        let alternate = f.root.appendingPathComponent("다른 위치", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: alternate.appendingPathComponent("회의"), withIntermediateDirectories: true)
        let existing = alternate.appendingPathComponent("회의/전체.m4a")
        let before = f.folder.appendingPathComponent("전체.m4a")
        try Data([3]).write(to: existing)
        try Data([4]).write(to: before)
        try Data("[]".utf8).write(to: f.folder.appendingPathComponent(RecordingRanges.fileName))
        let roots: Set<URL> = [f.root.resolvingSymlinksInPath().standardizedFileURL]
        let shelf = await RecoveryShelf.scan(roots: roots)
        let entry = try #require(shelf.entries.first)
        await #expect(throws: RecordingError.self) { try await shelf.perform(entry, to: f.journal, roots: roots) }
        #expect(RecordingRecovery.isPending(in: f.folder))
        let saved = try await shelf.perform(entry, to: alternate, roots: roots)
        #expect(saved.deletingLastPathComponent().path == alternate.resolvingSymlinksInPath().path)
        #expect(FileManager.default.fileExists(atPath: saved.appendingPathComponent(RecordingRanges.fileName).path))
        #expect(try Data(contentsOf: existing) == Data([3]))
        #expect(try Data(contentsOf: before) == Data([4]))
        #expect(!RecordingRecovery.isPending(in: f.folder))
        #expect(try fm.contentsOfDirectory(atPath: alternate.path).count == 2)
        #expect(try await RecordingStore.duration(saved.appendingPathComponent("전체.m4a")) > 1.2)
    }

    @Test func failedAlternateRecoveryShowsErrorAndPreservesOriginal() async throws {
        let f = try RecoveryFixture()
        defer { f.clean() }
        try f.writeBoth()
        let alternate = f.root.appendingPathComponent("다른 위치", isDirectory: true)
        try FileManager.default.createDirectory(at: alternate, withIntermediateDirectories: false)
        let source = f.journal.appendingPathComponent("시스템.pcm")
        let invalid = Data(repeating: 0, count: 100)
        try invalid.write(to: source)
        let result = await RecordingRecovery.recover(in: [f.root])
        let roots: Set<URL> = [f.root.resolvingSymlinksInPath().standardizedFileURL]
        let shelf = await RecoveryShelf.scan(roots: roots)
        let entry = try #require(shelf.entries.first)
        #expect(result.failures[entry.folder]?.contains("손상") == true)
        await #expect(throws: RecordingError.self) { try await shelf.perform(entry, to: alternate, roots: roots) }
        #expect(try Data(contentsOf: source) == invalid)
        #expect(try FileManager.default.contentsOfDirectory(atPath: alternate.path).isEmpty)
    }

    @Test func shelfIgnoresSymlinksAndRejectsExternalPCM() async throws {
        let f = try RecoveryFixture()
        defer { f.clean() }
        let fm = FileManager.default
        try f.writeBoth()
        let link = f.root.appendingPathComponent("별칭")
        try fm.createSymbolicLink(at: link, withDestinationURL: f.folder)
        let roots: Set<URL> = [f.root.resolvingSymlinksInPath().standardizedFileURL]
        #expect(await RecoveryShelf.scan(roots: roots).entries.count == 1)
        let external = f.root.appendingPathComponent("시스템.pcm")
        let source = f.journal.appendingPathComponent("시스템.pcm")
        try fm.moveItem(at: source, to: external)
        try fm.createSymbolicLink(at: source, withDestinationURL: external)
        let shelf = await RecoveryShelf.scan(roots: roots)
        #expect(shelf.entries.isEmpty)
        #expect(shelf.warnings.count == 1)
        #expect(await RecordingRecovery.recover(in: [f.root]).folders.isEmpty)
        #expect(RecordingRecovery.isPending(in: f.folder))
        #expect(fm.fileExists(atPath: external.path))
    }

    @Test func previousEditAndRecoveredOriginalStaySeparate() async throws {
        let f = try RecoveryFixture()
        defer { f.clean() }
        try f.writeBoth()
        let output = f.folder.appendingPathComponent("전체.m4a")
        let before = Data("편집된 파일".utf8)
        try before.write(to: output)
        let info = RecordingInfo(title: "기존 편집", audioFile: "전체.m4a", createdAt: Date(), mainOffset: 1)
        try JSONEncoder().encode(info).write(to: f.folder.appendingPathComponent(RecordingInfo.fileName))
        let result = await RecordingRecovery.recover(in: [f.root])
        #expect(result.errors.isEmpty)
        #expect(result.folders.count == 1)
        let restored = try #require(result.folders.first)
        #expect(restored != f.folder)
        #expect(try await RecordingStore.duration(restored.appendingPathComponent("전체.m4a")) >= 1.24)
        #expect(try Data(contentsOf: output) == before)
        #expect(!RecordingRecovery.isPending(in: f.folder))
        #expect(await RecordingRecovery.recover(in: [f.root]).folders.isEmpty)
    }
}
