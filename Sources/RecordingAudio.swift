import AVFoundation

enum RecordingAudio {
    /// 말소리를 알아듣는 용도의 저장 형식. 녹음 트랙과 합본이 함께 쓴다.
    static let speechSampleRate: Double = 24_000
    static let speechBitRate = 48_000

    static func writeMono(_ input: URL, to output: URL, sampleRate: Double, bitRate: Int? = nil) async throws {
        let asset = AVURLAsset(url: input)
        let assetTracks = try await asset.load(.tracks)
        let tracks = assetTracks.filter { $0.mediaType == .audio }
        let unreadable = RecordingError.invalid("소리를 읽을 수 없는 파일입니다: \(input.lastPathComponent)")
        guard !tracks.isEmpty else { throw unreadable }

        let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
        let settings: [String: Any]
        if let bitRate {
            settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: bitRate]
        } else {
            settings = pcm.settings
        }
        let destination = try AVAudioFile(forWriting: output, settings: settings,
                                          commonFormat: .pcmFormatInt16, interleaved: true)
        // 단일 오디오 파일은 변환기에 EOF까지 전달해 리샘플러에 남은 마지막 샘플도 기록한다.
        if assetTracks.count == 1, let source = try? AVAudioFile(forReading: input), source.length > 0 {
            try convert(source: source, destination: destination, target: pcm, unreadable: unreadable)
            return
        }
        let reader = try AVAssetReader(asset: asset)
        let mix = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: pcm.settings)
        mix.alwaysCopiesSampleData = false
        guard reader.canAdd(mix) else { throw unreadable }
        reader.add(mix)
        guard reader.startReading() else { throw reader.error ?? unreadable }
        defer { reader.cancelReading() }

        var wroteAudio = false
        var pcmBuffer: AVAudioPCMBuffer?
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let sample = mix.copyNextSampleBuffer() else { return false }
            let frames = AVAudioFrameCount(sample.numSamples)
            guard frames > 0 else { return true }
            if (pcmBuffer?.frameCapacity ?? 0) < frames {
                pcmBuffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: frames)
            }
            guard let buffer = pcmBuffer else { throw unreadable }
            buffer.frameLength = frames
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                                    into: buffer.mutableAudioBufferList)
            guard status == noErr else { throw unreadable }
            try destination.write(from: buffer)
            wroteAudio = true
            return true
        }) {}
        guard reader.status == .completed, wroteAudio else {
            throw reader.error ?? unreadable
        }
    }

    private static func convert(source: AVAudioFile, destination: AVAudioFile, target: AVAudioFormat,
                                unreadable: RecordingError) throws {
        guard let converter = AVAudioConverter(from: source.processingFormat, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 32_768),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 16_384) else { throw unreadable }
        converter.downmix = true
        let length = source.length
        var inputError: Error?
        while true {
            try Task.checkCancellation()
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { packets, inputStatus in
                let remaining = length - source.framePosition
                guard remaining > 0 else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    let count = min(AVAudioFramePosition(min(packets, input.frameCapacity)), remaining)
                    try source.read(into: input, frameCount: AVAudioFrameCount(count))
                    guard input.frameLength > 0 else {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                } catch {
                    inputError = error
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            if let inputError { throw inputError }
            if let error { throw error }
            guard status != .error else { throw unreadable }
            if output.frameLength > 0 { try destination.write(from: output) }
            if status == .endOfStream { break }
        }
        guard destination.framePosition > 0 else { throw unreadable }
    }
}
