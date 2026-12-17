import Accelerate
import AVFoundation
import OSLog

/// 시스템 소리와 독립 마이크 입력을 각각 m4a 파일로 쓴다.
final class AudioSink: NSObject, @unchecked Sendable {
    let queue = DispatchQueue(label: "MeetingRecorder.audio")
    let folder: URL
    var onStop: ((Error) -> Void)?

    private let system: TrackWriter
    private let microphone: TrackWriter
    private let systemNormalizer = AudioNormalizer(channels: 2)
    private let microphoneNormalizer = AudioNormalizer(channels: 1)
    private struct Mute {
        var on = false
        var resumeTime: CMTime = .negativeInfinity
    }
    private var microphoneMute = Mute()
    private var systemMute = Mute()
    private var pauseTime: CMTime?
    private var resumeTime: CMTime = .negativeInfinity
    private var pausedDuration: CMTime = .zero
    // 정지 직전의 지연된 버퍼는 경계까지만 저장한다. 정지 중인 버퍼는 복사를 생략한다.
    func discardingInput(at time: CMTime) -> Bool { pauseTime.map { time >= $0 } ?? false }
    private var inputFailure: Error?
    private var journal: RecordingJournal?
    private var verifiedTracks = Set<URL>()
    private var quality = RecordingQualityMeter()

    // 마지막으로 읽어 간 뒤의 최대 소리 크기(0~1)
    private let levelLock = NSLock()
    private var systemPeak: Float = 0
    private var microphonePeak: Float = 0

    init(folder: URL, canAppend: @escaping (AVAssetWriterInput) -> Bool = { $0.isReadyForMoreMediaData }) {
        self.folder = folder
        system = TrackWriter(url: folder.appendingPathComponent("시스템.m4a"), canAppend: canAppend)
        microphone = TrackWriter(url: folder.appendingPathComponent("마이크.m4a"), canAppend: canAppend)
    }

    func setMicrophoneMuted(_ muted: Bool, at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        queue.sync {
            guard muted != microphoneMute.on else { return }
            microphoneMute.on = muted
            if !muted { microphoneMute.resumeTime = time }
            microphoneNormalizer.reset()
            levelLock.withLock { microphonePeak = 0 }
        }
    }

    /// 끈 동안에도 같은 길이의 무음을 써서 두 트랙의 시간축을 유지한다.
    func setSystemMuted(_ muted: Bool, at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        queue.sync {
            guard muted != systemMute.on else { return }
            systemMute.on = muted
            if !muted { systemMute.resumeTime = time }
            systemNormalizer.reset()
            levelLock.withLock { systemPeak = 0 }
        }
    }

    func setPaused(_ paused: Bool, at time: CMTime) {
        queue.sync {
            if paused {
                guard pauseTime == nil else { return }
                pauseTime = time
            } else {
                guard let began = pauseTime, time >= began else { return }
                pausedDuration = CMTimeAdd(pausedDuration, CMTimeSubtract(time, began))
                resumeTime = time
                pauseTime = nil
            }
            systemNormalizer.reset()
            microphoneNormalizer.reset()
            levelLock.withLock { systemPeak = 0; microphonePeak = 0 }
            if paused {
                queue.async { [self] in
                    do { try journal?.synchronize() }
                    catch { inputFailure = error; onStop?(error) }
                }
            }
        }
    }

    /// AAC와 복구용 PCM에 같은 시각을 기록해 일시정지 구간이 복구 후에도 남지 않게 한다.
    private func adjusted(_ sample: CMSampleBuffer) throws -> CMSampleBuffer {
        guard pausedDuration > .zero else { return sample }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: CMTimeSubtract(sample.presentationTimeStamp, pausedDuration),
            decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        try checkAudio(CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
            sampleBuffer: sample, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &retimed),
            "일시정지 구간 제외")
        guard let retimed else { throw CaptureFailure.message("녹음 재개 시각을 맞출 수 없습니다.") }
        return retimed
    }

    /// 두 캡처 모두 queue에서 호출한다. 파일 쓰기와 변환기의 동시 접근을 막는다.
    func append(_ sampleBuffer: CMSampleBuffer, microphone isMicrophone: Bool) {
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }
        guard inputFailure == nil else { return }
        do {
            guard let clipped = try AudioSamples.slice(sampleBuffer, from: resumeTime, until: pauseTime) else { return }
            let normalizer = isMicrophone ? microphoneNormalizer : systemNormalizer
            // 다시 켠 뒤 늦게 도착한 버퍼도 캡처 시각으로 걸러낸다.
            let mute = isMicrophone ? microphoneMute : systemMute
            let silence = mute.on || clipped.presentationTimeStamp < mute.resumeTime
            let input = silence ? try AudioSamples.silence(matching: clipped) : clipped
            guard let converted = try normalizer.convert(input) else { return }
            let sample = try adjusted(converted)
            if journal == nil { journal = try RecordingJournal(folder: folder) }
            try journal?.append(sample, microphone: isMicrophone)
            let writer = isMicrophone ? microphone : system
            writer.append(sample)
            let level = Self.level(of: sample)
            quality.observe(microphone: isMicrophone, start: sample.presentationTimeStamp.seconds,
                            duration: Double(sample.numSamples) / 48_000, level: level, muted: silence)
            levelLock.withLock {
                if isMicrophone { microphonePeak = max(microphonePeak, level) }
                else { systemPeak = max(systemPeak, level) }
            }
        } catch {
            inputFailure = error
            onStop?(error)
        }
    }

    /// 캡처 시작이 완료되기 전에 첫 버퍼 저장이 실패한 경우도 호출자에게 전달한다.
    func checkInputFailure() throws {
        try queue.sync { if let inputFailure { throw inputFailure } }
    }

    /// 화면 갱신 때마다 호출한다. 읽은 뒤 0으로 되돌린다.
    func takeLevels() -> (system: Float, microphone: Float) {
        levelLock.withLock {
            defer { systemPeak = 0; microphonePeak = 0 }
            return (systemPeak, microphonePeak)
        }
    }

    /// 버퍼의 최대 진폭을 -50dB~0dB 범위의 0~1 값으로 바꾼다.
    private static func level(of sampleBuffer: CMSampleBuffer) -> Float {
        guard let asbd = sampleBuffer.formatDescription?.audioStreamBasicDescription else { return 0 }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        var peak: Float = 0
        try? sampleBuffer.withAudioBufferList { buffers, _ in
            for buffer in buffers {
                guard let data = buffer.mData else { continue }
                if isFloat {
                    let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                    var m: Float = 0
                    vDSP_maxmgv(data.assumingMemoryBound(to: Float.self), 1, &m, vDSP_Length(count))
                    peak = max(peak, m)
                } else if asbd.mBitsPerChannel == 16 {
                    let count = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
                    let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Int16.self), count: count)
                    let m = samples.reduce(0) { max($0, abs(Int32($1))) }
                    peak = max(peak, Float(m) / 32768)
                }
            }
        }
        let db = 20 * log10(max(peak, 0.000_01))
        return min(max((db + 50) / 50, 0), 1)
    }

    /// 캡처가 멈춘 뒤 호출한다. 내용이 있는 트랙과 실패한 트랙의 오류를 돌려준다.
    func finish() async -> (tracks: [Track], errors: [String]) {
        queue.sync {}  // 대기 중인 버퍼를 먼저 비운다.
        var tracks: [Track] = []
        var errors: [String] = []
        if let inputFailure { errors.append("오디오 입력 저장 실패: \(inputFailure.localizedDescription)") }
        do { try journal?.finish() }
        catch { errors.append("복구 원본 저장 실패: \(error.localizedDescription)") }
        let canRecover = errors.isEmpty
        for (name, channels) in RecordingJournal.names {
            let writer = channels == 1 ? microphone : system
            guard writer.receivedFrames > 0 else { continue }
            if let track = await writer.finish() {
                tracks.append(track)
            } else if canRecover, let journal {
                // 인코더가 밀려도 캡처 큐에서 기다리거나 버퍼를 쌓지 않는다.
                do {
                    let track = try await RecordingRecovery.restoreTrack(name: name, channels: channels,
                        directory: journal.directory, destination: writer.url, expectedFrames: writer.receivedFrames)
                    tracks.append(track)
                } catch { errors.append("\(name) 복구 실패: \(error.localizedDescription)") }
            } else {
                errors.append("\(name) 저장 실패: \(writer.error ?? "녹음 원본을 확인하세요.")")
            }
        }
        if errors.isEmpty { verifiedTracks = Set(tracks.map(\.url)) }
        return (tracks, errors)
    }

    func qualityReport(withMicrophone: Bool) -> RecordingQuality {
        queue.sync { quality.report(withMicrophone: withMicrophone) }
    }

    /// 합본과 트랙 저장까지 성공한 뒤에만 복구 원본을 제거한다.
    func completeRecovery(tracks: [Track]) throws {
        guard let journal, !verifiedTracks.isEmpty, verifiedTracks == Set(tracks.map(\.url)) else {
            throw RecordingError.invalid("저장을 확인하지 못해 복구 원본을 보관했습니다.")
        }
        try journal.complete(tracks: tracks, folder: folder)
    }
}

let audioLog = Logger(subsystem: "local.cothe.MeetingRecorder", category: "audio")

struct Track {
    let url: URL
    let startTime: CMTime
}

/// 첫 버퍼의 형식에 맞춰 AAC 인코더를 만든다.
final class TrackWriter {
    let url: URL
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var startTime: CMTime?
    private(set) var error: String?
    private(set) var receivedFrames: Int64 = 0
    private var writtenFrames: Int64 = 0
    private let canAppend: (AVAssetWriterInput) -> Bool

    init(url: URL, canAppend: @escaping (AVAssetWriterInput) -> Bool = { $0.isReadyForMoreMediaData }) {
        self.url = url
        self.canAppend = canAppend
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        receivedFrames += Int64(sampleBuffer.numSamples)
        guard error == nil else { return }
        if writer == nil { setUp(with: sampleBuffer) }
        guard let writer, let input else { return }
        guard writer.status == .writing else { return noteFailure(writer) }
        guard canAppend(input) else { return noteFailure(writer, "인코더 지연으로 저장 시 원본에서 복구합니다.") }
        guard input.append(sampleBuffer) else { return noteFailure(writer) }
        writtenFrames += Int64(sampleBuffer.numSamples)
    }

    func finish() async -> Track? {
        guard let writer, let input, let startTime else { return nil }
        guard error == nil, receivedFrames == writtenFrames else {
            if writer.status == .writing { writer.cancelWriting() }
            return nil
        }
        guard writer.status == .writing else {
            noteFailure(writer)
            return nil
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            noteFailure(writer)
            return nil
        }
        guard let duration = try? await RecordingStore.duration(url),
              duration + 0.1 >= Double(writtenFrames) / 48_000 else {
            noteFailure(writer, "저장된 음성이 입력보다 짧아 복구 원본을 사용합니다.")
            return nil
        }
        return Track(url: url, startTime: startTime)
    }

    private func noteFailure(_ writer: AVAssetWriter?, _ fallback: String = "알 수 없는 오류") {
        guard error == nil else { return }
        let message = writer?.error.map { "\($0.localizedDescription) (\(($0 as NSError).code))" } ?? fallback
        error = message
        audioLog.error("\(self.url.lastPathComponent, privacy: .public) 저장 실패: \(message, privacy: .public)")
    }

    private func setUp(with sampleBuffer: CMSampleBuffer) {
        guard let format = sampleBuffer.formatDescription,
              let asbd = format.audioStreamBasicDescription else {
            return noteFailure(nil, "오디오 형식을 읽지 못했습니다")
        }
        audioLog.info("""
            \(self.url.lastPathComponent, privacy: .public) 입력 형식: \(asbd.mSampleRate, privacy: .public)Hz \
            \(asbd.mChannelsPerFrame, privacy: .public)ch \(asbd.mBitsPerChannel, privacy: .public)bit \
            flags=\(asbd.mFormatFlags, privacy: .public)
            """)
        // 말소리를 알아듣는 용도라 24kHz 모노 48kbps로 저장한다("용량 줄이기"와 같은 형식).
        // 48kHz 스테레오·기본 비트레이트보다 파일과 인코딩 부하가 크게 줄어든다.
        // 입력은 AudioNormalizer가 항상 48kHz로 맞추므로 블루투스 마이크에서도 이 비트레이트를 쓸 수 있다.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: RecordingAudio.speechSampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: RecordingAudio.speechBitRate,
        ]
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: format)
            input.expectsMediaDataInRealTime = true
            guard writer.canApply(outputSettings: settings, forMediaType: .audio), writer.canAdd(input) else {
                return noteFailure(nil, "이 오디오 형식으로 m4a 파일을 저장할 수 없습니다")
            }
            writer.add(input)
            guard writer.startWriting() else { return noteFailure(writer) }
            let start = sampleBuffer.presentationTimeStamp
            writer.startSession(atSourceTime: start)
            self.writer = writer
            self.input = input
            startTime = start
        } catch {
            noteFailure(nil, error.localizedDescription)
        }
    }
}
