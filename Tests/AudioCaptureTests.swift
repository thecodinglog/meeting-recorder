import AVFoundation
import Testing
@testable import MeetingRecorder

private func tone(rate: Double = 48_000, channels: AVAudioChannelCount = 1,
                  seconds: Double = 0.1, time: Double = 100) throws -> CMSampleBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    let frames = AVAudioFrameCount(rate * seconds)
    let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    pcm.frameLength = frames
    for channel in 0..<Int(channels) {
        for frame in 0..<Int(frames) {
            pcm.floatChannelData![channel][frame] = 0.3 * sin(Float(frame) * 2 * .pi * 440 / Float(rate))
        }
    }
    return try AudioSamples.copy(pcm.audioBufferList, format: format, frames: Int(frames),
                                 time: CMTime(seconds: time, preferredTimescale: 1_000_000))
}

struct AudioCaptureTests {
    @Test func halBuffersAreCopiedWithTimestampAndBothChannels() throws {
        let sample = try tone(channels: 2, time: 42.25)
        #expect(CMSampleBufferDataIsReady(sample))
        #expect(sample.numSamples == 4_800)
        #expect(sample.presentationTimeStamp.seconds == 42.25)
        #expect(sample.formatDescription?.audioStreamBasicDescription?.mChannelsPerFrame == 2)
        // tone()의 원본 PCM은 이미 해제됐다. 복사된 양쪽 채널이 살아 있어야 한다.
        try sample.withAudioBufferList { buffers, _ in
            #expect(buffers.count == 2)
            for buffer in buffers {
                let values = UnsafeBufferPointer(start: buffer.mData!.assumingMemoryBound(to: Float.self), count: 4_800)
                #expect(values.map { abs($0) }.max()! > 0.29)
            }
        }
    }

    @Test func bluetoothFormatChangesKeepStableStorageFormat() throws {
        let normalizer = AudioNormalizer(channels: 1)
        for (index, rate) in [48_000.0, 16_000, 24_000, 48_000].enumerated() {
            let time = 100 + Double(index) * 0.1
            let converted = try normalizer.convert(tone(rate: rate, time: time))
            let sample = try #require(converted)
            let format = try #require(sample.formatDescription?.audioStreamBasicDescription)
            #expect(format.mSampleRate == 48_000)
            #expect(format.mChannelsPerFrame == 1)
            #expect(sample.presentationTimeStamp.seconds == time)
            #expect(abs(Double(sample.numSamples) / 48_000 - 0.1) < 0.005)
        }
    }

    /// 마이크 캡처 설정(48kHz Float32 모노 인터리브)은 목표 형식과 같다고 보고 변환 없이 통과한다.
    @Test func interleavedMonoMicrophoneSkipsConverter() throws {
        let interleaved = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: true)!
        let pcm = AVAudioPCMBuffer(pcmFormat: interleaved, frameCapacity: 480)!
        pcm.frameLength = 480
        let sample = try AudioSamples.copy(pcm.audioBufferList, format: interleaved, frames: 480,
                                           time: CMTime(seconds: 1, preferredTimescale: 48_000))
        let converted = try #require(try AudioNormalizer(channels: 1).convert(sample))
        #expect(converted === sample)
    }

    /// 변환 출력 버퍼를 재사용해도 앞서 돌려준 버퍼의 내용은 바뀌지 않는다.
    @Test func reusedConverterOutputDoesNotAliasEarlierSamples() throws {
        let normalizer = AudioNormalizer(channels: 1)
        let loud = try #require(try normalizer.convert(tone(rate: 16_000, time: 100)))
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
        pcm.frameLength = 1_600
        memset(pcm.floatChannelData![0], 0, 1_600 * 4)
        let quiet = try AudioSamples.copy(pcm.audioBufferList, format: format, frames: 1_600,
                                          time: CMTime(seconds: 100.1, preferredTimescale: 1_000_000))
        let silent = try #require(try normalizer.convert(quiet))
        #expect(loud.formatDescription === silent.formatDescription)
        func peak(_ sample: CMSampleBuffer) throws -> Float {
            var peak: Float = 0
            try sample.withAudioBufferList { buffers, _ in
                let values = UnsafeBufferPointer(start: buffers[0].mData!.assumingMemoryBound(to: Float.self),
                                                 count: sample.numSamples)
                peak = values.map { abs($0) }.max() ?? 0
            }
            return peak
        }
        #expect(silent.numSamples > 0)
        #expect(try peak(loud) > 0.2)
    }

    @Test func separateTracksAndMixPreserveBothInputsAndStartOffset() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = AudioSink(folder: folder)
        // 마이크가 늦게 시작하고 도중 입력 주파수가 바뀌는 통화를 재현한다.
        for index in 0..<15 {
            let system = try tone(channels: 2, time: 100 + Double(index) * 0.1)
            let mic = try tone(rate: index < 8 ? 16_000 : 24_000, time: 100.25 + Double(index) * 0.1)
            sink.queue.sync {
                sink.append(system, microphone: false)
                sink.append(mic, microphone: true)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let levels = sink.takeLevels()
        #expect(levels.system > 0.5)
        #expect(levels.microphone > 0.5)
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        #expect(result.tracks.count == 2)
        let system = try #require(result.tracks.first { $0.url.lastPathComponent == "시스템.m4a" })
        let mic = try #require(result.tracks.first { $0.url.lastPathComponent == "마이크.m4a" })
        #expect(abs(CMTimeSubtract(mic.startTime, system.startTime).seconds - 0.25) < 0.001)
        for track in result.tracks {
            let file = try AVAudioFile(forReading: track.url)
            // 트랙은 24kHz 모노로 저장한다. 1.5초 분량이면 36,000프레임 안팎이다.
            #expect(file.fileFormat.sampleRate == 24_000)
            #expect(file.fileFormat.channelCount == 1)
            #expect(file.length > 32_000)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800)!
            try file.read(into: buffer)
            let values = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            #expect(values.map { abs($0) }.max()! > 0.1)
        }
        let output = folder.appendingPathComponent("전체.m4a")
        try await Mixer.mix(result.tracks, to: output)
        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration).seconds
        #expect(duration > 1.6 && duration < 1.9)
    }

    @Test func stereoSystemAudioIsSavedAsMonoWithoutDroppingAChannel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = AudioSink(folder: folder)
        // 오른쪽 채널에만 소리가 있는 스테레오. 모노로 줄일 때 왼쪽 채널만 남기면 무음이 된다.
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        pcm.frameLength = 48_000
        for frame in 0..<48_000 {
            pcm.floatChannelData![0][frame] = 0
            pcm.floatChannelData![1][frame] = 0.4 * sin(Float(frame) * 2 * .pi * 440 / 48_000)
        }
        let sample = try AudioSamples.copy(pcm.audioBufferList, format: format, frames: 48_000,
                                           time: CMTime(seconds: 100, preferredTimescale: 1_000_000))
        sink.queue.sync { sink.append(sample, microphone: false) }
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        let track = try #require(result.tracks.first)
        let file = try AVAudioFile(forReading: track.url)
        #expect(file.fileFormat.sampleRate == 24_000)
        #expect(file.fileFormat.channelCount == 1)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 24_000)!
        try file.read(into: buffer)
        let values = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        #expect(values.map { abs($0) }.max()! > 0.1)
    }

    @Test func mutingMicrophonePreservesTimingAndSilencesRecoveryAudio() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = AudioSink(folder: folder)
        for index in 0..<10 {
            let time = 100 + Double(index) * 0.1
            if index == 2 { sink.setMicrophoneMuted(true) }
            // 0.5초의 버퍼는 스위치를 다시 켠 뒤에 도착한다.
            if index == 5 { sink.setMicrophoneMuted(false, at: CMTime(seconds: 100.6, preferredTimescale: 1000)) }
            let mic = try tone(rate: 16_000, time: time)
            let system = try tone(channels: 2, time: time)
            sink.queue.sync {
                sink.append(mic, microphone: true)
                sink.append(system, microphone: false)
            }
            let levels = sink.takeLevels()
            #expect(levels.system > 0.5)
            if (2...5).contains(index) { #expect(levels.microphone == 0) }
            else { #expect(levels.microphone > 0.5) }
            try await Task.sleep(for: .milliseconds(100))
        }
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        let recovered = folder.appendingPathComponent("복구.caf")
        let journal = folder.appendingPathComponent(RecordingJournal.directoryName).appendingPathComponent("마이크.pcm")
        let start = try RecordingRecovery.decode(source: journal, to: recovered)
        #expect(start?.seconds == 100)
        for url in [folder.appendingPathComponent("마이크.m4a"), recovered, folder.appendingPathComponent("시스템.m4a")] {
            let file = try AVAudioFile(forReading: url)
            let rate = file.processingFormat.sampleRate
            #expect(abs(Double(file.length) / rate - 1) < 0.08)
            for time in [0.1, 0.3, 0.51, 0.8] {
                file.framePosition = AVAudioFramePosition(time * rate)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512))
                try file.read(into: buffer)
                let values = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
                let peak = try #require(values.map { abs($0) }.max())
                if url.lastPathComponent != "시스템.m4a" && (0.2..<0.6).contains(time) { #expect(peak < 0.001) }
                else { #expect(peak > 0.1) }
            }
        }
    }

    @Test func mutingSystemAudioPreservesTimingAndKeepsMicrophone() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = AudioSink(folder: folder)
        for index in 0..<10 {
            let time = 100 + Double(index) * 0.1
            if index == 2 { sink.setSystemMuted(true) }
            if index == 5 { sink.setSystemMuted(false, at: CMTime(seconds: 100.6, preferredTimescale: 1000)) }
            let mic = try tone(time: time)
            let system = try tone(channels: 2, time: time)
            sink.queue.sync {
                sink.append(mic, microphone: true)
                sink.append(system, microphone: false)
            }
            let levels = sink.takeLevels()
            #expect(levels.microphone > 0.5)
            #expect((2...5).contains(index) ? levels.system == 0 : levels.system > 0.5)
            try await Task.sleep(for: .milliseconds(100))
        }
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        // 복구용 원본에도 끈 구간의 소리를 남기지 않는다.
        let recovered = folder.appendingPathComponent("복구.caf")
        let journal = folder.appendingPathComponent(RecordingJournal.directoryName).appendingPathComponent("시스템.pcm")
        _ = try RecordingRecovery.decode(source: journal, to: recovered)
        for url in [folder.appendingPathComponent("시스템.m4a"), recovered] {
            let file = try AVAudioFile(forReading: url)
            let rate = file.processingFormat.sampleRate
            #expect(abs(Double(file.length) / rate - 1) < 0.08)
            for (time, silent) in [(0.1, false), (0.3, true), (0.51, true), (0.8, false)] {
                file.framePosition = AVAudioFramePosition(time * rate)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512))
                try file.read(into: buffer)
                let peak = try #require(UnsafeBufferPointer(start: buffer.floatChannelData![0],
                                                            count: Int(buffer.frameLength)).map { abs($0) }.max())
                #expect(silent ? peak < 0.001 : peak > 0.1)
            }
        }
    }

    @Test func mutedSystemAudioDoesNotRaiseSilenceWarnings() {
        var state = RecordingAlertState(now: 0)
        #expect(state.observe(now: 90, system: 0, microphone: 1, micEnabled: true, systemEnabled: false).isEmpty)
        #expect(state.observe(now: 149, system: 0, microphone: 1, micEnabled: true).isEmpty)
        #expect(state.observe(now: 150, system: 0, microphone: 1, micEnabled: true) == [.system])
    }

    @Test func systemOnlyRecordingDoesNotCreateMicrophoneFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = AudioSink(folder: folder)
        let sample = try tone(channels: 2, seconds: 0.5)
        sink.queue.sync { sink.append(sample, microphone: false) }
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        #expect(result.tracks.count == 1)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("마이크.m4a").path))
    }
}

struct AudioBackpressureTests {
    @Test func delayedEncoderRestoresAudioFromJournal() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var count = 0
        let sink = AudioSink(folder: folder, canAppend: { input in
            count += 1
            return count != 4 && input.isReadyForMoreMediaData
        })
        for i in 0..<10 {
            let sample = try tone(time: 100 + Double(i) / 10)
            sink.queue.sync { sink.append(sample, microphone: true) }
        }
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        #expect(count <= 4)
        let track = try #require(result.tracks.first)
        #expect(abs(try await RecordingStore.duration(track.url) - 1) < 0.05)
        let file = try AVAudioFile(forReading: track.url)
        for time in [0.05, 0.35, 0.95] {
            file.framePosition = AVAudioFramePosition(time * file.processingFormat.sampleRate)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512))
            try file.read(into: buffer)
            let values = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            #expect(values.contains { abs($0) > 0.1 })
        }
        #expect(RecordingRecovery.isPending(in: folder))
        try FileManager.default.copyItem(at: track.url, to: folder.appendingPathComponent("전체.m4a"))
        try sink.completeRecovery(tracks: result.tracks)
        #expect(!RecordingRecovery.isPending(in: folder))
    }

    @Test func damagedFallbackIsNeverCommitted() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = AudioSink(folder: folder, canAppend: { _ in false })
        for i in 0..<2 {
            let sample = try tone(time: 100 + Double(i) / 10)
            sink.queue.sync { sink.append(sample, microphone: true) }
        }
        let source = folder.appendingPathComponent(RecordingJournal.directoryName).appendingPathComponent("마이크.pcm")
        // 첫 레코드 뒤를 잘라 다음 레코드 자리를 빈 공간으로 만든다.
        let frames = try Data(contentsOf: source).subdata(in: 8..<12).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(RecordingJournal.headerSize) + UInt64(frames) * 2)
        try handle.close()
        let result = await sink.finish()
        #expect(!result.errors.isEmpty)
        #expect(result.tracks.isEmpty)
        #expect(throws: RecordingError.self) { try sink.completeRecovery(tracks: result.tracks) }
        #expect(RecordingRecovery.isPending(in: folder))
    }

    /// MR_AUDIO_PROBE=hour는 1시간 분량을 20배속으로 입력하고 임시 공간을 약 450MB 쓴다.
    /// realtime은 30초, sustained는 2분 동안 실제 속도로 입력한다. whisper만 로컬 모델을 실행한다.
    @Test func syntheticResourceProbe() async throws {
        guard let mode = ProcessInfo.processInfo.environment["MR_AUDIO_PROBE"] else { return }
        let seconds: Int
        let speed: Int
        switch mode {
        case "hour": (seconds, speed) = (3600, 20)
        case "sustained": (seconds, speed) = (120, 1)
        case "realtime": (seconds, speed) = (30, 1)
        case "burst": (seconds, speed) = (30, 0)
        case "whisper": (seconds, speed) = (6, 0)
        default: throw RecordingError.invalid("지원하지 않는 MR_AUDIO_PROBE 값입니다.")
        }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        func usage(_ who: Int32 = RUSAGE_SELF) -> (cpu: Double, rss: Double) {
            var u = rusage()
            getrusage(who, &u)
            let cpu = Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) +
                Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1_000_000
            return (cpu, Double(u.ru_maxrss) / 1_048_576)
        }
        let sink = AudioSink(folder: folder)
        let mic = try tone(seconds: 0.01)
        let system = try tone(channels: 2, seconds: 0.01)
        let count = seconds * 100
        let inputs = speed > 0 ? [true, false] : [true]
        let start = usage()
        let clock = ContinuousClock.now
        var previous = try #require(ResourceSample.read())
        var maxCPU = 0.0
        for i in 0..<count {
            for isMic in inputs {
                var sample: CMSampleBuffer?
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                    presentationTimeStamp: CMTime(value: 10000 + Int64(i), timescale: 100), decodeTimeStamp: .invalid)
                let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                    sampleBuffer: isMic ? mic : system, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &sample)
                guard status == noErr, let sample else { throw RecordingError.invalid("합성 입력 생성 실패") }
                sink.queue.sync { sink.append(sample, microphone: isMic) }
            }
            if speed > 0, (i + 1).isMultiple(of: speed) {
                try await Task.sleep(until: clock.advanced(by: .milliseconds(10 * ((i + 1) / speed))), clock: .continuous)
                if (i + 1).isMultiple(of: 500 * speed) {
                    try sink.checkInputFailure()
                    let sample = try #require(ResourceSample.read())
                    maxCPU = max(maxCPU, sample.percentage(since: previous))
                    previous = sample
                    if (i + 1).isMultiple(of: 3000 * speed) {
                        print("AUDIO_SAMPLE audioSeconds=\((i+1)/100) memoryMiB=\(Double(sample.memory)/1_048_576)")
                    }
                }
            }
        }
        let captured = usage()
        let elapsed = clock.duration(to: .now)
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        #expect(result.tracks.count == inputs.count)
        for track in result.tracks {
            let length = try await RecordingStore.duration(track.url)
            #expect(abs(length - Double(seconds)) < 0.1)
            print("AUDIO_TRACK name=\(track.url.lastPathComponent) seconds=\(length)")
        }
        let directory = folder.appendingPathComponent(RecordingJournal.directoryName)
        for (name, isMicrophone) in RecordingJournal.names where inputs.contains(isMicrophone) {
            let pcm = directory.appendingPathComponent(name + ".pcm")
            let bytes = try pcm.resourceValues(forKeys: [.fileSizeKey]).fileSize
            // 480프레임 입력마다 24kHz 모노 240프레임과 마지막 필터 지연분 레코드 하나.
            #expect(bytes == (count + 1) * RecordingJournal.headerSize + count * 240 * 2)
        }
        let mix = folder.appendingPathComponent("전체.m4a")
        if result.tracks.count == 1 { try fm.copyItem(at: result.tracks[0].url, to: mix) }
        else { try await Mixer.mix(result.tracks, to: mix) }
        let length = try await RecordingStore.duration(mix)
        #expect(abs(length - Double(count) / 100) < 0.1)
        try sink.completeRecovery(tracks: result.tracks)
        #expect(!RecordingRecovery.isPending(in: folder))
        let end = usage()
        print("AUDIO_CAPTURE elapsed=\(elapsed) maxWindowCPU=\(maxCPU)")
        print("AUDIO_PROBE mode=\(mode) duration=\(length) captureCPUSeconds=\(captured.cpu-start.cpu) saveCPUSeconds=\(end.cpu-captured.cpu) peakRSSMiB=\(end.rss)")
        if mode == "whisper" {
            let childStart = usage(RUSAGE_CHILDREN)
            let began = ProcessInfo.processInfo.systemUptime
            let output = try await Transcriber.transcribe(folder: folder)
            let childEnd = usage(RUSAGE_CHILDREN)
            let elapsed = ProcessInfo.processInfo.systemUptime - began
            print("TRANSCRIPTION_PROBE seconds=\(elapsed) childCPUSeconds=\(childEnd.cpu - childStart.cpu) childPeakRSSMiB=\(childEnd.rss)")
            #expect(fm.fileExists(atPath: output.path))
        }
    }
}

extension AudioCaptureTests {
    @Test(arguments: [false, true])
    func pauseRemovesBothTracksFromFilesAndRecovery(restore: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sink = AudioSink(folder: folder, canAppend: { !restore && $0.isReadyForMoreMediaData })
        func at(_ t: Double) -> CMTime { CMTime(seconds: t, preferredTimescale: 48_000) }
        func append(_ t: Double) throws {
            for mic in [true, false] {
                let input = try tone(channels: mic ? 1 : 2, seconds: 0.25, time: t)
                sink.queue.sync { sink.append(input, microphone: mic) }
            }
        }
        try append(100)
        sink.setPaused(true, at: at(100.25))
        try append(103)
        sink.setPaused(false, at: at(125.25))
        try append(120) // 장치에서 늦게 도착한 일시정지 구간
        try append(125.25)
        sink.setPaused(true, at: at(125.5))
        sink.setPaused(false, at: at(132.5))
        try append(132.375) // 재개 시각 뒤쪽 절반만 저장
        sink.setPaused(true, at: at(132.75))
        try append(132.625) // 정지 시각 앞쪽 절반만 저장
        try append(140)
        let result = await sink.finish()
        #expect(result.errors.isEmpty)
        #expect(result.tracks.count == 2)
        for (name, _) in RecordingJournal.names {
            let journal = folder.appendingPathComponent(RecordingJournal.directoryName).appendingPathComponent(name + ".pcm")
            let journalBytes = try journal.resourceValues(forKeys: [.fileSizeKey]).fileSize
            // 0.75초가 한 구간으로 이어진다. 입력 4개와 마지막 필터 지연분 레코드, 24kHz 모노 18,000프레임.
            #expect(journalBytes == 5 * RecordingJournal.headerSize + 18_000 * 2)
            let output = folder.appendingPathComponent(name + ".m4a")
            #expect(abs(try await RecordingStore.duration(output) - 0.75) < 0.05)
        }
    }
}

struct AudioHealthTests {
    /// 0.1초 버퍼를 연속으로 넣고 나온 진단 문장을 모은다.
    private func feed(_ health: inout AudioHealth, microphone: Bool = true, from: Double, until: Double,
                      peak: Float, muted: Bool = false) -> [String] {
        var messages: [String] = []
        var time = from
        while time < until - 0.000_1 {
            messages += health.observe(microphone: microphone, start: time, duration: 0.1, peak: peak, muted: muted)
            time += 0.1
        }
        return messages
    }

    @Test func reportsSilenceAfterDeviceSwitchAndItsEnd() {
        var health = AudioHealth()
        #expect(feed(&health, from: 0, until: 10, peak: 0.3).isEmpty)
        let silent = feed(&health, from: 10, until: 20, peak: 0)
        #expect(silent == ["마이크 5초 이상 무음 (녹음 00:00:10부터)"])
        let resumed = feed(&health, from: 20, until: 21, peak: 0.3)
        #expect(resumed == ["마이크 소리 재개: 무음 10.0초 (녹음 00:00:20)"])
    }

    @Test func shortPausesAndMuteAreNotSilence() {
        var health = AudioHealth()
        #expect(feed(&health, from: 0, until: 4, peak: 0).isEmpty)
        #expect(feed(&health, from: 4, until: 5, peak: 0.3).isEmpty)
        #expect(feed(&health, from: 5, until: 20, peak: 0, muted: true).isEmpty)
    }

    @Test func reportsInputGapsAndBackwardTime() {
        var health = AudioHealth()
        _ = feed(&health, from: 0, until: 1, peak: 0.3)
        #expect(feed(&health, from: 3, until: 3.1, peak: 0.3) == ["마이크 입력 공백 2.0초 (녹음 00:00:03)"])
        #expect(feed(&health, from: 1, until: 1.1, peak: 0.3) == ["마이크 입력 시각 역행 2.1초 (녹음 00:00:01)"])
    }

    @Test func minuteSummaryShowsMissingMicrophone() {
        var health = AudioHealth()
        let messages = feed(&health, microphone: false, from: 0, until: 60.1, peak: 0.5)
        #expect(messages.count == 1)
        #expect(messages.first?.hasPrefix("1분 요약 (녹음 00:01:00): 마이크 없음 | 시스템 입력 60.") == true)
        #expect(messages.first?.hasSuffix("최대 -6.0dB, 무음 0%") == true)
    }
}
