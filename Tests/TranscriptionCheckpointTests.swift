import AVFoundation
import Testing
@testable import MeetingRecorder

struct TranscriptionCheckpointTests {
    private typealias Segment = Transcriber.Segment
    private let line = Segment(start: 0.125, end: 0.75, speaker: "화자", text: "합성 발화")

    @Test func resumesAfterFailureAndTornWriteWithANewTemporaryMix() async throws {
        let test = try Example()
        defer { test.remove() }
        var calls = 0
        do {
            _ = try await test.run { _ in
                calls += 1
                if calls == 3 { throw CocoaError(.fileReadUnknown) }
                if calls == 2 { return [] }
                test.diagnostic.warnings.append("인식 경고")
                return [line]
            }
            Issue.record("모의 오류가 전달되지 않았습니다.")
        } catch let error as CocoaError {
            #expect(error.code == .fileReadUnknown)
        }
        #expect(calls == 3)
        let attrs = try FileManager.default.attributesOfItem(atPath: test.checkpoint.path)
        #expect(attrs[.type] as? FileAttributeType == .typeRegular)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
        let handle = try FileHandle(forWritingTo: test.checkpoint)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0, 0, 0, 35, 1]))
        try handle.close()

        test.diagnostic.warnings = []
        calls = 0
        let resumed = try await test.run { _ in
            calls += 1
            return [line]
        }
        #expect(calls == 2)
        #expect(test.diagnostic.warnings == ["인식 경고"])
        #expect(resumed.map(\.start) == [0.125, 2.125, 3.125])
        #expect(resumed.map(\.end) == [0.75, 2.75, 3.75])
        let all = try await test.run { _ in
            Issue.record("이미 처리한 구간을 다시 인식했습니다.")
            return []
        }
        #expect(all == resumed)
        let labeled = try Transcriber.applyingSpeakers(.init(labels: [1, 2, 1], speakers: 2), to: all, name: "화자")
        _ = try MeetingDocuments.saveTranscript(.init(title: "테스트", segments: labeled), in: test.folder, offset: 7)
        let document = try JSONDecoder().decode(TranscriptDocument.self,
            from: Data(contentsOf: test.folder.appendingPathComponent(MeetingDocuments.dataName)))
        #expect(document.segments.map(\.start) == [7.125, 9.125, 10.125])
        #expect(document.segments.map(\.speaker) == ["화자1", "화자2", "화자1"])
    }

    @Test(arguments: ["원음", "모델", "트랙", "트랙 시차", "편집 시차", "화자 수", "화자 구분", "손상"])
    func invalidatesStaleOrDamagedCheckpoint(change: String) async throws {
        let test = try Example()
        defer { test.remove() }
        var attempts = 0
        await #expect(throws: CancellationError.self) {
            _ = try await test.run { _ in
                attempts += 1
                if attempts == 2 { throw CancellationError() }
                return [line]
            }
        }
        #expect(attempts == 2)
        switch change {
        case "원음":
            // 길이와 수정 시각이 같아도 파일이 교체되면 이전 결과를 사용하지 않는다.
            let old = try FileManager.default.attributesOfItem(atPath: test.original.path)
            try Data([3, 4]).write(to: test.original, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: old[.modificationDate]!], ofItemAtPath: test.original.path)
        case "모델": try Data([5]).write(to: test.model)
        case "트랙": test.track = .microphone
        case "트랙 시차": try Data("{}".utf8).write(to: test.folder.appendingPathComponent(".tracks.json"))
        case "편집 시차": test.offset = 8
        case "화자 수": test.maxSpeakers = 2
        case "화자 구분": test.engine = .community1
        default:
            var data = try Data(contentsOf: test.checkpoint)
            data[data.count - 1] ^= 1
            try data.write(to: test.checkpoint)
        }
        var calls = 0
        let result = try await test.run { _ in
            calls += 1
            return []
        }
        #expect(calls == 4)
        #expect(result.isEmpty)
    }

    @Test func movesBoundaryToQuietFramesWithoutDroppingOrRepeatingSamples() async throws {
        let test = try Example()
        defer { test.remove() }
        test.samples.replaceSubrange(27_200..<30_400, with: repeatElement(0, count: 3_200))
        var joined: [Int16] = []
        var lengths: [Int64] = []
        let segments = try await test.run(window: 32_000) { url in
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
            lengths.append(file.length)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000)!
            while file.framePosition < file.length {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(16_000, file.length - file.framePosition)))
                try #require(buffer.frameLength > 0)
                joined += UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength))
            }
            return [.init(start: 0, end: 9, speaker: "화자", text: "시험")]
        }
        #expect(joined == test.samples)
        #expect(lengths == [28_800, 35_200])
        #expect(segments.map(\.start) == [0, 1.8])
        #expect(segments.map(\.end) == [1.8, 4])
    }

    @Test func shortFileUsesOriginalWAVAndCreatesNoCheckpoint() async throws {
        let test = try Example()
        defer { test.remove() }
        let result = try await test.run(window: 64_000) { url in
            #expect(url.lastPathComponent != "구간.wav")
            return [line]
        }
        #expect(result == [line])
        #expect(!FileManager.default.fileExists(atPath: test.checkpoint.path))
    }

    @Test func inputChangedDuringRecognitionCannotBeCommitted() async throws {
        let test = try Example()
        defer { test.remove() }
        await #expect(throws: RecordingError.self) {
            _ = try await test.run { _ in
                try Data([2]).write(to: test.original)
                return [line]
            }
        }
        #expect(try Data(contentsOf: test.checkpoint).isEmpty)
    }

    @Test func refusesSymlinkAndStillRecognizesWithoutSavingProgress() async throws {
        let test = try Example()
        defer { test.remove() }
        try FileManager.default.createSymbolicLink(at: test.checkpoint, withDestinationURL: test.original)
        let result = try await test.run { _ in [line] }
        #expect(result.count == 4)
        #expect(test.diagnostic.warnings.count == 1)
        #expect(try Data(contentsOf: test.original) == Data([1, 2]))
    }

    private final class Example {
        let folder: URL
        let diagnostic: TranscriptionDiagnostics
        var original: URL { folder.appendingPathComponent("시스템.m4a") }
        var model: URL { folder.appendingPathComponent("모델") }
        var checkpoint: URL { folder.appendingPathComponent("test.checkpoint") }
        var track = TranscriptionTrack.full
        var engine = SpeakerEngine.ecapa
        var maxSpeakers: Int?
        var offset: Double = 7
        var samples = [Int16](repeating: 1234, count: 64_000)

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            diagnostic = try TranscriptionDiagnostics(source: folder, temporaryRoot: folder)
            try Data([1, 2]).write(to: original)
            try Data([3]).write(to: model)
        }

        func remove() { try? FileManager.default.removeItem(at: folder) }

        func run(window: Int64 = 16_000, recognize: (URL) async throws -> [Segment]) async throws -> [Segment] {
            let wav = diagnostic.work.appendingPathComponent("\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: wav) }
            let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
            do {
                let writer = try AVAudioFile(forWriting: wav, settings: format.settings,
                                             commonFormat: .pcmFormatInt16, interleaved: true)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
                buffer.frameLength = buffer.frameCapacity
                buffer.int16ChannelData![0].update(from: samples, count: samples.count)
                try writer.write(from: buffer)
            }
            let recording = SavedRecording(folder: folder, title: "시험", audio: original, createdAt: Date(),
                                           mainOffset: 7, transcriptOutdated: false)
            let input = try TranscriptionInput(file: wav, recording: recording, track: track, engine: engine,
                                               maxSpeakers: maxSpeakers, tools: [model.path])
            return try await TranscriptionCheckpoint.recognize(wav: wav, input: input, offset: offset,
                checkpoint: checkpoint, diagnostic: diagnostic, window: window, run: recognize)
        }
    }
}
