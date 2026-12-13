import Accelerate
import AVFoundation

struct PlaybackSilence: Sendable {
    static let rangeLimit = 4_096
    private(set) var ranges: [Range<Double>] = []
    private var start: Double?
    private var end = 0.0
    private static let margin = 0.25

    // 건너뛰기용 구간의 앞뒤에 남겨 둔 소리까지 포함해서 무음 길이를 계산한다.
    var longSilenceSeconds: Double {
        ranges.reduce(0.0) { $0 + ($1.upperBound - $1.lowerBound) + Self.margin * 2 }
    }

    init(ranges: [Range<Double>] = []) {
        self.ranges = ranges
    }

    mutating func observe(start time: Double, end finish: Double, peak: Float) {
        guard time.isFinite, finish.isFinite, finish > time, ranges.count < Self.rangeLimit else { return }
        if time > end + 0.05 || peak > 0.003 { close() }
        if peak <= 0.003, start == nil { start = time }
        end = finish
    }

    mutating func close() {
        if let start, end - start >= 2, ranges.count < Self.rangeLimit {
            ranges.append((start + Self.margin)..<(end - Self.margin))
        }
        start = nil
    }

    func target(at time: Double) -> Double? {
        var low = 0, high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].upperBound <= time { low = mid + 1 } else { high = mid }
        }
        guard low < ranges.count, ranges[low].contains(time) else { return nil }
        return ranges[low].upperBound
    }
}

enum RecordingWaveform {
    struct Analysis: Sendable {
        var peaks: [Float] = []
        var silence = PlaybackSilence()
    }

    /// 파일 전체를 메모리에 올리지 않고 일정한 수의 최대 진폭으로 축약한다.
    static func load(_ url: URL, duration: Double, bins: Int = 900) async throws -> [Float] {
        try await analyze(url, duration: duration, bins: bins).peaks
    }

    /// 목록에서 파형을 요청한 녹음만 캐시한다. 파일을 직접 읽는 호출은 캐시를 거치지 않는다.
    static func analyze(_ recording: SavedRecording, duration: Double, bins: Int = 900,
                        cache: WaveformCache? = .standard) async throws -> Analysis {
        guard let cache else { return try await analyze(recording.audio, duration: duration, bins: bins) }
        return try await cache.resolve(recording, duration: duration, bins: bins) {
            try await analyze(recording.audio, duration: duration, bins: bins)
        }
    }

    static func analyze(_ url: URL, duration: Double, bins: Int = 900) async throws -> Analysis {
        let worker = Task.detached(priority: .utility) {
            try await read(url, duration: duration, bins: bins)
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private static func read(_ url: URL, duration: Double, bins: Int) async throws -> Analysis {
        guard duration.isFinite, duration > 0, bins > 0 else { return Analysis() }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return Analysis() }
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return Analysis() }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RecordingError.invalid("파형을 읽지 못했습니다.") }
        defer { reader.cancelReading() }
        var peaks = [Float](repeating: 0, count: bins)
        var silence = PlaybackSilence()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else { return false }
            guard let asbd = sample.formatDescription?.audioStreamBasicDescription,
                  asbd.mSampleRate > 0, asbd.mBitsPerChannel == 32 else { return true }
            let seconds = max(0, sample.presentationTimeStamp.seconds)
            let framesPerBin = max(1, duration * asbd.mSampleRate / Double(bins))
            let baseFrame = seconds.isFinite ? seconds * asbd.mSampleRate : 0
            try sample.withAudioBufferList { buffers, _ in
                for buffer in buffers {
                    guard let data = buffer.mData else { continue }
                    let channels = max(1, Int(buffer.mNumberChannels))
                    let frames = min(sample.numSamples, Int(buffer.mDataByteSize) / (4 * channels))
                    let samples = data.assumingMemoryBound(to: Float.self)
                    var frame = 0
                    while frame < frames {
                        let bin = min(bins - 1, max(0, Int((baseFrame + Double(frame)) / framesPerBin)))
                        let next = min(frames, max(frame + 1, Int(ceil(Double(bin + 1) * framesPerBin - baseFrame))))
                        var peak: Float = 0
                        vDSP_maxmgv(samples.advanced(by: frame * channels), 1, &peak, vDSP_Length((next - frame) * channels))
                        peaks[bin] = max(peaks[bin], min(peak, 1))
                        if buffers.count == 1 {
                            silence.observe(start: seconds + Double(frame) / asbd.mSampleRate,
                                            end: min(duration, seconds + Double(next) / asbd.mSampleRate), peak: peak)
                        }
                        frame = next
                    }
                }
            }
            return true
        }) {}
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? RecordingError.invalid("파형을 끝까지 읽지 못했습니다.") }
        silence.close()
        return Analysis(peaks: peaks, silence: silence)
    }
}

enum TrimTimelineMath {
    static func time(at x: Double, width: Double, duration: Double) -> Double {
        guard width > 28, duration.isFinite, duration > 0, x.isFinite else { return 0 }
        return min(max((x - 14) / (width - 28), 0), 1) * duration
    }
    static func start(_ value: Double, end: Double, duration: Double) -> Double {
        min(max(value.isFinite ? value : 0, 0), max(0, min(end, duration) - min(0.1, duration)))
    }
    static func end(_ value: Double, start: Double, duration: Double) -> Double {
        max(min(value.isFinite ? value : duration, duration), min(duration, max(0, start) + min(0.1, duration)))
    }
}
