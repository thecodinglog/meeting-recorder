import AVFoundation

enum AudioSamples {
    /// 정지·재개 시각에 걸치는 PCM만 잘라 변환기에 넘긴다. 각 채널의 바이트 범위를 따로 계산한다.
    static func slice(_ sample: CMSampleBuffer, from resume: CMTime, until pause: CMTime?) throws -> CMSampleBuffer? {
        let start = sample.presentationTimeStamp
        guard let description = sample.formatDescription, start.isNumeric else { return nil }
        if let pause, start >= pause { return nil }
        if pause == nil, start >= resume { return sample }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let rate = CMTimeScale(format.sampleRate.rounded())
        guard rate > 0 else { return nil }
        func offset(_ time: CMTime) -> Int {
            let delta = CMTimeSubtract(time, start)
            return min(sample.numSamples, Int(CMTimeConvertScale(delta, timescale: rate,
                method: .roundTowardPositiveInfinity).value))
        }
        let first = start < resume ? offset(resume) : 0
        let last = pause.map(offset) ?? sample.numSamples
        guard last > first else { return nil }
        guard first != 0 || last != sample.numSamples else { return sample }
        let count = last - first
        let stride = Int(format.streamDescription.pointee.mBytesPerFrame)
        guard stride > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            throw CaptureFailure.message("일시정지 구간을 분리할 수 없습니다.")
        }
        pcm.frameLength = pcm.frameCapacity
        let destination = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        try sample.withAudioBufferList { input, _ in
            guard input.count == destination.count else { throw CaptureFailure.message("채널 수를 확인할 수 없습니다.") }
            for index in input.indices {
                guard let src = input[index].mData, let dst = destination[index].mData,
                      last * stride <= Int(input[index].mDataByteSize),
                      count * stride <= Int(destination[index].mDataByteSize) else {
                    throw CaptureFailure.message("오디오 데이터 길이가 맞지 않습니다.")
                }
                memcpy(dst, src.advanced(by: first * stride), count * stride)
            }
        }
        // 잘라낸 PCM은 원본과 배치가 같으므로 원본 형식 설명을 그대로 쓴다.
        return try copy(pcm.audioBufferList, description: description, frames: count,
                        time: CMTimeAdd(start, CMTime(value: Int64(first), timescale: rate)))
    }

    static func silence(matching sample: CMSampleBuffer) throws -> CMSampleBuffer {
        guard let description = sample.formatDescription,
              let pcm = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(cmAudioFormatDescription: description),
                                         frameCapacity: AVAudioFrameCount(sample.numSamples)) else {
            throw CaptureFailure.message("무음 버퍼를 만들지 못했습니다.")
        }
        pcm.frameLength = pcm.frameCapacity
        for buffer in UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList) {
            guard let data = buffer.mData else { throw CaptureFailure.message("무음 버퍼가 비어 있습니다.") }
            memset(data, 0, Int(buffer.mDataByteSize))
        }
        return try copy(pcm.audioBufferList, description: description, frames: sample.numSamples,
                        time: sample.presentationTimeStamp)
    }

    /// 버퍼마다 만들지 않도록 호출처가 한 번 만들어 재사용한다. CMFormatDescription은 불변이라 스레드 간 공유해도 된다.
    static func description(for format: AVAudioFormat) throws -> CMAudioFormatDescription {
        var description: CMAudioFormatDescription?
        try checkAudio(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            asbd: format.streamDescription, layoutSize: 0, layout: nil, magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &description), "오디오 형식 생성")
        guard let description else { throw CaptureFailure.message("오디오 형식이 없습니다.") }
        return description
    }

    static func copy(_ data: UnsafePointer<AudioBufferList>, format: AVAudioFormat,
                     frames: Int, time: CMTime) throws -> CMSampleBuffer {
        try copy(data, description: description(for: format), frames: frames, time: time)
    }

    /// HAL 버퍼는 콜백 뒤 재사용되므로 CMSampleBuffer가 소유하는 메모리로 복사한다.
    static func copy(_ data: UnsafePointer<AudioBufferList>, description: CMAudioFormatDescription,
                     frames: Int, time: CMTime) throws -> CMSampleBuffer {
        var sample: CMSampleBuffer?
        try checkAudio(CMAudioSampleBufferCreateWithPacketDescriptions(allocator: kCFAllocatorDefault,
            dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: description, sampleCount: frames, presentationTimeStamp: time,
            packetDescriptions: nil, sampleBufferOut: &sample), "오디오 버퍼 생성")
        guard let sample else { throw CaptureFailure.message("오디오 버퍼가 없습니다.") }
        try checkAudio(CMSampleBufferSetDataBufferFromAudioBufferList(sample,
            blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: data), "오디오 버퍼 복사")
        try checkAudio(CMSampleBufferSetDataReady(sample), "오디오 버퍼 준비")
        return sample
    }
}

/// AirPods 통화 모드의 16/24kHz 입력도 저장 중에는 고정 48kHz PCM으로 바꾼다.
/// sink.queue에서만 사용한다.
final class AudioNormalizer {
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?
    // 같은 형식이 이어지는 동안 버퍼마다 형식·출력 버퍼를 새로 만들지 않는다.
    private var inputDescription: CMAudioFormatDescription?
    private var inputFormat: AVAudioFormat?
    private var targetDescription: CMAudioFormatDescription?
    private var output: AVAudioPCMBuffer?

    init(channels: AVAudioChannelCount) {
        target = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels)!
    }

    func reset() { converter = nil }

    func convert(_ sample: CMSampleBuffer) throws -> CMSampleBuffer? {
        guard let description = sample.formatDescription else {
            throw CaptureFailure.message("입력 오디오 형식이 없습니다.")
        }
        let inputFormat: AVAudioFormat
        if let cached = self.inputFormat, let previous = inputDescription,
           previous === description || CMFormatDescriptionEqual(previous, otherFormatDescription: description) {
            inputFormat = cached
        } else {
            inputFormat = AVAudioFormat(cmAudioFormatDescription: description)
            inputDescription = description
            self.inputFormat = inputFormat
        }
        if inputFormat == target {
            converter = nil
            return sample
        }
        if converter?.inputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: target)
            converter?.primeMethod = .none
        }
        guard let converter else { throw CaptureFailure.message("오디오 변환기를 만들지 못했습니다.") }
        let capacity = AVAudioFrameCount(ceil(Double(sample.numSamples) * target.sampleRate / inputFormat.sampleRate) + 32)
        // 결과는 copy가 새 메모리로 복사하므로 출력 버퍼는 다음 변환에 다시 쓴다.
        if self.output.map({ $0.frameCapacity < capacity }) ?? true {
            self.output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
        }
        guard let output = self.output else {
            throw CaptureFailure.message("오디오 변환 버퍼를 만들지 못했습니다.")
        }
        output.frameLength = 0
        try sample.withAudioBufferList { buffers, _ in
            guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, bufferListNoCopy: buffers.unsafePointer) else {
                throw CaptureFailure.message("입력 오디오 버퍼를 읽지 못했습니다.")
            }
            if inputFormat.sampleRate == target.sampleRate {
                // 같은 주파수의 PCM 변환은 동기 API로 모든 프레임을 한 번에 옮긴다.
                try converter.convert(to: output, from: input)
                return
            }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if supplied { state.pointee = .noDataNow; return nil }
                supplied = true
                state.pointee = .haveData
                return input
            }
            if let error { throw error }
            if status == .error { throw CaptureFailure.message("오디오 형식을 변환하지 못했습니다.") }
        }
        guard output.frameLength > 0 else { return nil }
        if targetDescription == nil { targetDescription = try AudioSamples.description(for: target) }
        guard let targetDescription else { throw CaptureFailure.message("오디오 형식이 없습니다.") }
        return try AudioSamples.copy(output.audioBufferList, description: targetDescription,
                                     frames: Int(output.frameLength), time: sample.presentationTimeStamp)
    }
}
