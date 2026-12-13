import AVFoundation
import Testing
@testable import MeetingRecorder

struct RecordingFeatureTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

        func make(_ title: String, audio: Bool = false) throws -> SavedRecording {
            let folder = root.appendingPathComponent(title, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("전체.m4a")
            if audio {
                let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
                let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
                pcm.frameLength = pcm.frameCapacity
                for i in 0..<48_000 { pcm.floatChannelData![0][i] = 0.15 }
                let file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1
                ])
                try file.write(from: pcm)
            } else {
                try Data([1]).write(to: url)
            }
            return try RecordingStore.recording(in: folder)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @MainActor @Test func favoriteSurvivesRenameTrimAndReopeningWithoutChangingDocumentRevision() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let recording = try fixture.make("회의", audio: true)
        let library = RecordingLibrary(baseFolder: fixture.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        let revision = library.documentRevision
        library.setFavorite(recording, enabled: true)
        #expect(library.documentRevision == revision)
        #expect(library.items.first?.favorite == true)
        #expect(library.selected?.favorite == true)
        library.name = "주간 회의"
        await library.rename()
        #expect(library.selected?.title == "주간 회의")
        #expect(library.selected?.favorite == true)
        library.trimStart = 0.1
        library.trimEnd = 0.9
        let trimmed = await library.trim(includingTracks: false)
        #expect(trimmed)
        let reopened = RecordingLibrary(baseFolder: fixture.root, automaticMaintenance: false, playbackMuted: true)
        await reopened.refresh()
        let updated = try #require(reopened.selected)
        #expect(updated.favorite)
        reopened.setFavorite(updated, enabled: false)
        #expect(try !RecordingStore.recording(in: updated.folder).favorite)
    }

    @Test func favoritesRejectUnrelatedMarkersPendingRecoveryAndStaleSnapshots() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let recording = try fixture.make("회의")
        let file = recording.folder.appendingPathComponent(RecordingFavorite.fileName)
        let unexpected = Data("사용자가 만든 파일".utf8)
        try unexpected.write(to: file)
        #expect(throws: (any Error).self) { try RecordingFavorite.set(true, for: recording) }
        #expect(try Data(contentsOf: file) == unexpected)
        try FileManager.default.removeItem(at: file)
        try RecordingFavorite.set(true, for: recording)
        #expect(throws: RecordingError.self) { try RecordingFavorite.set(false, for: recording) }
        let favorite = try RecordingStore.recording(in: recording.folder)
        let pending = recording.folder.appendingPathComponent(RecordingJournal.directoryName)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
        #expect(throws: RecordingError.self) { try RecordingFavorite.set(false, for: favorite) }
        #expect(try RecordingStore.recording(in: recording.folder).favorite)
    }

    @Test func favoritesUpdateStaleMatchesWithoutReorderingPeersOrShowingRemovedFolders() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let items = try ["첫째", "둘째", "셋째", "넷째"].map { try fixture.make($0) }
        let hits = items.reversed().map { RecordingSearchHit(recording: $0, source: "메모·태그") }
        let order = RecordingFavorite.Ordering()
        #expect(order.rows(items, matching: hits) == hits)
        var updated = items
        updated[1].favorite = true
        updated[2].favorite = true
        #expect(order.rows(updated, matching: nil).map(\.recording.title) == ["둘째", "셋째", "첫째", "넷째"])
        updated.removeFirst()
        let shown = order.rows(updated, matching: hits)
        #expect(shown.map(\.recording.title) == ["셋째", "둘째", "넷째"])
        #expect(shown.map(\.recording.favorite) == [true, true, false])
        #expect(shown.allSatisfy { $0.source == "메모·태그" })
        #expect(order.rows(updated, matching: []).isEmpty)
    }

    @MainActor @Test func sidebarQueueSeparatesKindsAndMapsImportedResultsToTheirNewFolder() throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let original = try fixture.make("원본")
        let imported = try fixture.make("가져온 녹음")
        let queue = TranscriptionQueue()
        queue.setSavingRecording(true)
        let overview = RecordingQueueOverview(queue: queue)
        let minutes = MeetingMinutesRequest(title: "회의", provider: .codex, model: "test", extraRequest: "")
        let count = queue.enqueue([.init(source: original.folder), .init(source: original.folder, minutes: minutes)])
        #expect(count == 2)
        #expect(overview.folders[original.folder]?.transcript?.status == .waiting)
        #expect(overview.folders[original.folder]?.minutes?.status == .waiting)
        var first = try #require(queue.items.first)
        let second = try #require(queue.items.last)
        first.status = .transcribing
        let active = RecordingQueueOverview.index([first, second], processing: imported.folder)
        #expect(active[imported.folder]?.transcript?.status == .transcribing)
        #expect(active[original.folder]?.transcript == nil)
        #expect(active[original.folder]?.minutes?.status == .waiting)
        first.status = .failed
        var retry = first
        retry.id = UUID()
        retry.status = .completed
        retry.output = original.folder.appendingPathComponent(MeetingDocuments.transcriptName)
        let complete = RecordingQueueOverview.index([first, retry], processing: nil)
        #expect(complete[original.folder]?.transcript?.status == .completed)
        queue.removeAllWaiting()
        #expect(overview.folders.isEmpty)
    }

    @Test func statisticsClipToEditedTimelineUnifyOverlapsAndIgnoreInvalidTimestamps() async throws {
        let segments: [Transcriber.Segment] = [
            .init(start: 0, end: 3, speaker: "가", text: ""),
            .init(start: 2, end: 5, speaker: "가", text: ""),
            .init(start: 4, end: 7, speaker: "나", text: ""),
            .init(start: 8, end: 14, speaker: "가", text: ""),
            .init(start: 20, end: 22, speaker: "다", text: ""),
            .init(start: .nan, end: 6, speaker: "다", text: ""),
            .init(start: 7, end: .infinity, speaker: "다", text: ""),
            .init(start: 8, end: 7, speaker: "다", text: "")
        ]
        for items in [segments, Array(segments.reversed())] {
            let result = try await MeetingStatistics.calculate(segments: items, offset: 2, duration: 10)
            #expect(result.speech == 9)
            #expect(result.estimatedSilence == 1)
            #expect(result.silenceShare == 0.1)
            #expect(result.speakers.map(\.id) == ["가", "나"])
            #expect(result.speakers.map(\.seconds) == [7, 3])
            #expect(result.speakers.map(\.share) == [0.7, 0.3])
        }
    }

    @Test func statisticsHandleTenThousandSegmentsAndCancellation() async throws {
        let segments = (0..<10_000).map { index in
            Transcriber.Segment(start: Double(index), end: Double(index) + 0.5,
                                speaker: index.isMultiple(of: 2) ? "가" : "나", text: "")
        }
        let result = try await MeetingStatistics.calculate(segments: segments, offset: 0, duration: 10_000)
        #expect(result.speakers.map(\.seconds) == [2_500, 2_500])
        #expect(result.estimatedSilence == 5_000)
        let empty = try await MeetingStatistics.calculate(segments: [], offset: 0, duration: 10)
        #expect(empty.speakers.isEmpty)
        #expect(empty.silenceShare == 1)
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MeetingStatistics.calculate(segments: segments, offset: 0, duration: 10_000)
        }
        await #expect(throws: CancellationError.self) { try await job.value }
    }
}
