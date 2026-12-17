import AVFoundation
import Testing
@testable import MeetingRecorder

struct TranscriptPlaybackTests {
    @Test func clickedLineUsesLocalTimeAndStartsAtThatLine() throws {
        let index = try TranscriptPlayback(segments: [
            .init(start: 1, end: 2, speaker: "화자1", text: "편집 전"),
            .init(start: 15.2, end: 18, speaker: "화자1", text: "확인"),
            .init(start: 9, end: 11, speaker: "화자2", text: "처음"),
            .init(start: 18, end: 20, speaker: "화자2", text: "편집 후")
        ], offset: 10, duration: 8)
        #expect(index.cues.map(\.text) == ["처음", "확인"])
        #expect(index.cues[0].playFrom == 0)
        #expect(abs(index.cues[1].playFrom - 5.2) < 0.001)
        // 누른 발화가 곧바로 현재 발화가 되어야 작은 버튼이 일시정지로 바뀐다.
        #expect(TranscriptPlayback.current(in: index.cues, at: index.cues[1].playFrom) == 1)
        #expect(TranscriptPlayback.current(in: index.cues, at: 0) == 2)
        #expect(TranscriptPlayback.current(in: index.cues, at: 1) == nil)
        #expect(TranscriptPlayback.current(in: index.cues, at: 5.3) == 1)
        #expect(TranscriptPlayback.current(in: index.cues, at: 8) == nil)
    }

    @Test func speakerAndSearchUseLibraryMatchingRules() async throws {
        let index = try TranscriptPlayback(segments: [
            .init(start: 1, end: 3, speaker: "화자1", text: "새 프로젝트"),
            .init(start: 3, end: 4, speaker: "화자2", text: "프로젝투 일정"),
            .init(start: 4, end: 5, speaker: "화자(미확인)", text: "시제품 검토")
        ], offset: 0, duration: 5)
        #expect(index.speakers == ["화자1", "화자2", "화자(미확인)"])
        let all = try await index.filtered(query: "프로젝트", speaker: "", names: [:])
        #expect(all.map(\.id) == [0, 1])
        let filtered = try await index.filtered(query: "프로젝트", speaker: "화자2", names: [:])
        #expect(filtered.map(\.id) == [1])
        let named = try await index.filtered(query: "홍길동", speaker: "", names: ["화자1": "홍길동"])
        #expect(named.map(\.id) == [0])
        let unknown = try await index.filtered(query: "시제품검토", speaker: "", names: [:])
        #expect(unknown.map(\.id) == [2])
    }

    @Test func minutesSkipWallClockInvalidAndOutOfRangeReferences() throws {
        let minutes = """
        - 이전 회의 [00:00:12]
        - 담당자 확인 [00:00:15], [00:00:26]
        - 다음 회의 오후 3:20
        - 범위 밖 [0:33:14] 및 00:88:22
        - 결정 | [00:24] |
        """
        let index = try TranscriptPlayback(minutes: minutes, offset: 15.7, duration: 15)
        #expect(index.cues.count == 3)
        #expect(index.cues.map { Int($0.start * 10 + 0.5) } == [0, 83, 103])
        #expect(TranscriptPlayback.firstTimestamp("논의 1:02:03") == 3723)
        #expect(TranscriptPlayback.firstTimestamp("시작 18:30") == nil)
        #expect(TranscriptPlayback.firstTimestamp("기한 [11:98]") == nil)
    }

    @Test func clipExportPreservesRecordingAndExistingFiles() async throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let recording = base.appendingPathComponent("보관/회의", isDirectory: true)
        let output = base.appendingPathComponent("내보내기", isDirectory: true)
        try manager.createDirectory(at: recording, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        try manager.createDirectory(at: output, withIntermediateDirectories: true)
        let source = recording.appendingPathComponent("전체.m4a")
        try makeAudio(at: source)
        let item = try RecordingStore.recording(in: recording)
        let original = try Data(contentsOf: source)
        let name = TranscriptClip.destination(in: output, title: "일정/기획", start: 0.3, end: 1.4)
        try await TranscriptClip.export(item, start: 0.3, end: 1.4, to: name)
        #expect(abs(try await RecordingStore.duration(name) - 1.1) < 0.1)
        let copy = try Data(contentsOf: name)
        let other = TranscriptClip.destination(in: output, title: "일정/기획", start: 0.3, end: 1.4)
        #expect(name != other)
        await #expect(throws: RecordingError.self) {
            try await TranscriptClip.export(item, start: 0, end: 1, to: name)
        }
        await #expect(throws: RecordingError.self) {
            try await TranscriptClip.export(item, start: 0, end: 1, to: source)
        }
        await #expect(throws: RecordingError.self) {
            try await TranscriptClip.export(item, start: 0, end: 1, to: other, managedFolders: [output])
        }
        #expect(try Data(contentsOf: source) == original)
        #expect(try Data(contentsOf: name) == copy)
        #expect(!manager.fileExists(atPath: other.path))
    }

    private func makeAudio(at url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let samples = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
        samples.frameLength = samples.frameCapacity
        for i in 0..<Int(samples.frameLength) { samples.floatChannelData![0][i] = sin(Float(i) * 0.1) * 0.2 }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000
        ])
        try file.write(from: samples)
    }
}
