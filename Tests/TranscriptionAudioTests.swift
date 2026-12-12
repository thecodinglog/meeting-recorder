import AVFoundation
import Testing
@testable import MeetingRecorder

struct TranscriptionAudioTests {
    @Test(arguments: [AVAudioChannelCount(1), AVAudioChannelCount(2)])
    func pcmTranscriptionAudioPreservesDuration(channels: AVAudioChannelCount) async throws {
        try await checkConversion(channels: channels, inputFormat: "wav")
    }

    @Test(arguments: [AVAudioChannelCount(1), AVAudioChannelCount(2)])
    func aacTranscriptionAudioPreservesDuration(channels: AVAudioChannelCount) async throws {
        try await checkConversion(channels: channels, inputFormat: "m4a")
    }

    private func checkConversion(channels: AVAudioChannelCount, inputFormat: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TranscriptionAudio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input.\(inputFormat)")
        let output = root.appendingPathComponent("output.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels)!
        // 입력 버퍼의 배수가 아닌 길이로 마지막 부분 버퍼와 EOF 처리를 검증한다.
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144_000)!
        pcm.frameLength = pcm.frameCapacity
        for channel in 0..<Int(channels) {
            for index in 0..<Int(pcm.frameLength) {
                pcm.floatChannelData![channel][index] = 0.2 * sin(Float(index) * 2 * .pi * 440 / 48_000)
            }
        }
        do {
            let settings: [String: Any] = inputFormat == "m4a"
                ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: channels]
                : format.settings
            let file = try AVAudioFile(forWriting: input, settings: settings)
            try file.write(from: pcm)
        }
        let original = try AVAudioFile(forReading: input)
        try await RecordingAudio.writeMono(input, to: output, sampleRate: 16_000)
        let converted = try AVAudioFile(forReading: output)
        #expect(converted.fileFormat.sampleRate == 16_000)
        #expect(converted.fileFormat.channelCount == 1)
        #expect(converted.fileFormat.commonFormat == .pcmFormatInt16)
        let expectedFrames = Double(original.length) * 16_000 / original.processingFormat.sampleRate
        #expect(abs(Double(converted.length) - expectedFrames) <= 1)
        let samples = AVAudioPCMBuffer(pcmFormat: converted.processingFormat, frameCapacity: 16_000)!
        try converted.read(into: samples, frameCount: 16_000)
        let values = UnsafeBufferPointer(start: samples.floatChannelData![0], count: Int(samples.frameLength))
        #expect(values.map { abs($0) }.max()! > 0.1)
    }
}
