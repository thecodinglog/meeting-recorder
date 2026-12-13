import AVFoundation

/// 트랙별 파일을 시작 시각에 맞춰 한 파일로 합친다.
enum Mixer {
    static func mix(_ tracks: [Track], to output: URL) async throws {
        guard let origin = tracks.map(\.startTime).min() else { return }
        let composition = AVMutableComposition()
        var expectedLength = 0.0

        for track in tracks {
            let asset = AVURLAsset(url: track.url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                  let target = composition.addMutableTrack(
                      withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw CocoaError(.fileReadCorruptFile) }
            let duration = try await asset.load(.duration)
            expectedLength = max(expectedLength, CMTimeSubtract(track.startTime, origin).seconds + duration.seconds)
            try target.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration),
                of: source,
                at: CMTimeSubtract(track.startTime, origin)
            )
        }

        let audioTracks = composition.tracks
        guard !audioTracks.isEmpty else { throw CocoaError(.fileReadCorruptFile) }

        // 음악용 프리셋(AppleM4A)은 말소리를 약 250kbps 스테레오로 저장해 녹음 용량의 대부분을 차지했다.
        // 트랙과 같은 24kHz 모노 48kbps로 저장한다.
        let reader = try AVAssetReader(asset: composition)
        let mixed = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: RecordingAudio.speechSampleRate,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        mixed.alwaysCopiesSampleData = false
        guard reader.canAdd(mixed) else { throw CocoaError(.fileReadCorruptFile) }
        reader.add(mixed)

        try? FileManager.default.removeItem(at: output)
        do {
            let writer = try AVAssetWriter(outputURL: output, fileType: .m4a)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: RecordingAudio.speechSampleRate,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: RecordingAudio.speechBitRate,
            ])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
            writer.add(input)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
            guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            writer.startSession(atSourceTime: .zero)

            let transferred = await AudioTransfer(mixed, input).run()
            guard transferred, reader.status == .completed else {
                reader.cancelReading()
                writer.cancelWriting()
                throw reader.error ?? writer.error ?? CocoaError(.fileWriteUnknown)
            }
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            guard abs(try await RecordingStore.duration(output) - expectedLength) <= 0.1 else {
                throw RecordingError.invalid("합본의 길이가 원본과 다릅니다.")
            }
        } catch {
            // 쓰다 만 합본을 완성된 녹음으로 보지 않도록 지운다.
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    /// 읽기와 인코딩, 종료 상태 변경은 같은 직렬 큐에서만 수행한다.
    private final class AudioTransfer: @unchecked Sendable {
        let source: AVAssetReaderAudioMixOutput
        let input: AVAssetWriterInput
        private var finished = false
        private var pace = FileProcessingPace(.mix)

        init(_ source: AVAssetReaderAudioMixOutput, _ input: AVAssetWriterInput) {
            self.source = source
            self.input = input
        }

        func run() async -> Bool {
            let queue = DispatchQueue(label: "MeetingRecorder.mixer", qos: .utility)
            return await withCheckedContinuation { done in
                input.requestMediaDataWhenReady(on: queue) { [self] in
                    guard !finished else { return }
                    while input.isReadyForMoreMediaData {
                        let appended: Bool? = autoreleasepool {
                            guard let sample = source.copyNextSampleBuffer() else { return nil }
                            return input.append(sample)
                        }
                        if appended != true {
                            finished = true
                            input.markAsFinished()
                            done.resume(returning: appended == nil)
                            return
                        }
                        pace.waitIfNeeded()
                    }
                }
            }
        }
    }
}
