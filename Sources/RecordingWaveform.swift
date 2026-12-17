import Accelerate
import AVFoundation

enum RecordingWaveform {
    struct Analysis: Sendable {
        var peaks: [Float] = []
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

    /// 확대한 구간만 읽는다. 전체 파일을 다시 해독하지 않으므로 몇십 초 구간은 바로 끝난다.
    static func detail(_ url: URL, from start: Double, to end: Double, bins: Int) async throws -> [Float] {
        let worker = Task.detached(priority: .userInitiated) {
            try await read(url, start: start, duration: end - start, bins: bins, limited: true).peaks
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private static func read(_ url: URL, start: Double = 0, duration: Double, bins: Int,
                             limited: Bool = false) async throws -> Analysis {
        guard duration.isFinite, duration > 0, start.isFinite, start >= 0, bins > 0 else { return Analysis() }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return Analysis() }
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        if limited {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                           duration: CMTime(seconds: duration, preferredTimescale: 48_000))
        }
        guard reader.canAdd(output) else { return Analysis() }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RecordingError.invalid("파형을 읽지 못했습니다.") }
        defer { reader.cancelReading() }
        var peaks = [Float](repeating: 0, count: bins)
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else { return false }
            guard let asbd = sample.formatDescription?.audioStreamBasicDescription,
                  asbd.mSampleRate > 0, asbd.mBitsPerChannel == 32 else { return true }
            let seconds = max(0, sample.presentationTimeStamp.seconds - start)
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
                        frame = next
                    }
                }
            }
            return true
        }) {}
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? RecordingError.invalid("파형을 끝까지 읽지 못했습니다.") }
        return Analysis(peaks: peaks)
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

/// 확대한 파형에서 화면에 보이는 시간 구간. 녹음 끝을 넘지 않도록 시작 위치를 맞춘다.
struct WaveformViewport: Equatable {
    static let inset = 14.0
    /// 가장 많이 확대해도 화면 너비에 2초가 보인다.
    static let minimumSpan = 2.0
    private(set) var zoom = 1.0
    private(set) var start = 0.0

    static func maxZoom(_ duration: Double) -> Double {
        duration.isFinite && duration > minimumSpan ? duration / minimumSpan : 1
    }
    func span(_ duration: Double) -> Double { max(duration, 0.01) / zoom }
    func end(_ duration: Double) -> Double { start + span(duration) }
    var zoomed: Bool { zoom > 1.001 }

    /// 기준 시각이 화면의 같은 자리에 남도록 확대 비율을 바꾼다.
    mutating func setZoom(_ value: Double, anchor: Double, duration: Double) {
        guard value.isFinite, anchor.isFinite, duration > 0 else { return }
        let ratio = min(max((anchor - start) / span(duration), 0), 1)
        zoom = min(max(value, 1), Self.maxZoom(duration))
        pan(to: anchor - ratio * span(duration), duration: duration)
    }

    mutating func pan(to value: Double, duration: Double) {
        guard value.isFinite else { return }
        start = min(max(value, 0), max(0, duration - span(duration)))
    }

    mutating func reset() { zoom = 1; start = 0 }

    func contains(_ time: Double, duration: Double) -> Bool { time >= start && time <= end(duration) }

    func time(at x: Double, width: Double, duration: Double) -> Double {
        start + TrimTimelineMath.time(at: x, width: width, duration: span(duration))
    }

    func x(of time: Double, width: Double, duration: Double) -> Double {
        Self.inset + (time - start) / span(duration) * max(width - 2 * Self.inset, 1)
    }
}
