import AVFoundation
import CryptoKit
import Darwin

/// 합본이나 편집 구간의 임시 파일은 재시작할 때마다 바뀐다. 실제 입력 트랙과 설정으로 작업을 식별한다.
struct TranscriptionInput {
    private let files: [URL]
    private let stamps: [String]
    private let options: [String]

    init(file: URL, recording: SavedRecording?, track: TranscriptionTrack, engine: SpeakerEngine, maxSpeakers: Int?,
         asr: TranscriptionEngine = .whisper, tools: [String]? = nil) throws {
        let tools = tools ?? Transcriber.fingerprintFiles(asr)
        var inputs = [file]
        if let recording {
            var names = [RecordingInfo.fileName, ".tracks.json"]
            if track == .full, RecordingStore.trackNames.contains(recording.audio.lastPathComponent) {
                // 예전 녹음은 열거 순서에 따라 기본 파일이 달라져도 같은 두 트랙을 합친다.
                names += RecordingStore.trackNames
            } else {
                names.append(recording.audio.lastPathComponent)
                if track != .full { names.append(track.rawValue + ".m4a") }
            }
            inputs = names.map { recording.folder.appendingPathComponent($0) }
        }
        files = inputs + tools.map { URL(fileURLWithPath: $0) }
        stamps = try files.map(Self.stamp)
        // Whisper의 기존 이어하기 기록이 그대로 쓰이도록 Whisper 값은 바꾸지 않는다.
        options = [asr == .whisper ? "ko-mc0-v2" : "ko-cohere2-v1", track.rawValue, engine.rawValue, maxSpeakers.map(String.init) ?? "auto",
                   recording?.editID?.uuidString ?? "", String(recording?.mainOffset ?? 0)]
    }

    private static func stamp(_ file: URL) throws -> String {
        let path = file.resolvingSymlinksInPath().path
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return "\(path) missing" }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
        return "\(path) \(info.st_dev) \(info.st_ino) \(info.st_size) " +
            "\(modified.tv_sec) \(modified.tv_nsec) \(changed.tv_sec) \(changed.tv_nsec)"
    }

    func validate() throws {
        guard try files.map(Self.stamp) == stamps else {
            throw RecordingError.invalid("전사 중 녹음이나 모델이 변경되었습니다. 다시 전사하세요.")
        }
    }

    func key(frames: Int64, window: Int64, offset: Double) throws -> Data {
        let values = options + stamps + [String(frames), String(window), String(offset)]
        return Data(SHA256.hash(data: try JSONEncoder().encode(values)))
    }
}

/// 16 kHz 모노 음성을 최대 약 5분씩 순서대로 인식한다. 화자 구분에는 전체 음성과 전체 발화를 넘긴다.
enum TranscriptionCheckpoint {
    private typealias Segment = Transcriber.Segment
    private static let rate: Int64 = 16_000
    private static let limit = 16 * 1_024 * 1_024

    private struct Block: Codable {
        let key: Data
        let start: Int64
        let end: Int64
        let segments: [Segment]
        let warnings: [String]
    }

    static func recognize(wav: URL, input: TranscriptionInput, offset: Double, checkpoint: URL?,
                          diagnostic: TranscriptionDiagnostics, window: Int64 = 300 * 16_000,
                          progress: @Sendable (String) async -> Void = { _ in },
                          run: (URL) async throws -> [Transcriber.Segment]) async throws -> [Transcriber.Segment] {
        let audio = try AVAudioFile(forReading: wav, commonFormat: .pcmFormatInt16, interleaved: true)
        guard window > 0, audio.processingFormat.channelCount == 1, audio.processingFormat.sampleRate == Double(rate)
            else { throw CocoaError(.fileReadCorruptFile) }
        guard audio.length > window else {
            await progress("음성 인식 중")
            return try await run(wav)
        }
        let length = audio.length
        let count = 1 + (length - 1) / window
        let key = try input.key(frames: length, window: window, offset: offset)
        let clip = diagnostic.work.appendingPathComponent("구간.wav")
        var journal = checkpoint.flatMap(Journal.init)
        let warning = "전사 중간 저장에 실패했습니다. 중단하면 일부 구간을 다시 처리할 수 있습니다."
        if checkpoint != nil, journal == nil { diagnostic.warnings.append(warning) }

        var result: [Segment] = []
        var start: Int64 = 0
        var bytes = 0
        var resumed: Int64 = 0
        for index in 1...count {
            try Task.checkCancellation()
            let target = length * index / count
            let radius = index == count ? 0 : min(40, (length / count) / (4 * step))
            if let (block, size) = journal?.next(key: key, start: start, target: target, tolerance: radius * step) {
                result += block.segments
                for message in block.warnings where !diagnostic.warnings.contains(message) {
                    diagnostic.warnings.append(message)
                }
                start = block.end
                bytes += size
                resumed = index
                continue
            }

            let prefix = resumed == 0 ? "" : "\(resumed)개 구간 복원 · "
            let status = "\(prefix)음성 인식 \(index)/\(count)"
            diagnostic.stage = status
            await progress(status)
            let end = try boundary(in: audio, near: target, radius: radius)
            defer { try? FileManager.default.removeItem(at: clip) }
            try copy(audio, from: start, to: end, into: clip)
            let warningCount = diagnostic.warnings.count
            let beginTime = Double(start) / Double(rate)
            let endTime = Double(end) / Double(rate)
            let segments = try await run(clip).map { segment in
                var value = segment
                value.start = min(endTime, max(beginTime, beginTime + segment.start))
                value.end = min(endTime, max(value.start, beginTime + segment.end))
                return value
            }
            try input.validate()
            let block = Block(key: key, start: start, end: end, segments: segments,
                              warnings: Array(diagnostic.warnings.dropFirst(warningCount)))
            let data = try JSONEncoder().encode(block)
            bytes += data.count + Journal.header
            guard bytes <= limit else { throw RecordingError.invalid("전사 결과가 너무 큽니다. 녹음을 나누어 전사하세요.") }
            do {
                try journal?.append(data)
            } catch {
                journal = nil
                diagnostic.warnings.append(warning)
            }
            result += segments
            start = end
        }
        if resumed == count { await progress("음성 인식 \(count)개 구간 복원 완료") }
        return result
    }

    // 목표 시각 앞뒤 8초에서 200ms 평균 에너지가 가장 작은 지점으로 경계를 옮긴다.
    // 양쪽 파일이 같은 프레임 경계를 사용하므로 소리를 건너뛰거나 중복해서 넣지 않는다.
    private static let step: Int64 = 3_200
    private static func boundary(in audio: AVAudioFile, near target: Int64, radius: Int64) throws -> Int64 {
        guard radius > 0 else { return target }
        let frames = AVAudioFrameCount(step)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: frames),
              let samples = buffer.int16ChannelData?[0] else { throw CocoaError(.fileReadUnknown) }
        audio.framePosition = target - radius * step - step / 2
        var minimum = Int64.max
        var best: Int64 = 0
        for i in -radius...radius {
            var energy: Int64 = 0
            var remaining = frames
            while remaining > 0 {
                try audio.read(into: buffer, frameCount: remaining)
                guard buffer.frameLength > 0, buffer.frameLength <= remaining else {
                    throw RecordingError.invalid("전사 구간 경계에서 소리를 읽지 못했습니다. \(audio.framePosition) 프레임")
                }
                for j in 0..<Int(buffer.frameLength) {
                    let value = Int64(samples[j])
                    energy += value * value
                }
                remaining -= buffer.frameLength
            }
            if energy < minimum || (energy == minimum && abs(i) < abs(best)) {
                minimum = energy
                best = i
            }
        }
        return target + best * step
    }

    private static func copy(_ audio: AVAudioFile, from start: Int64, to end: Int64, into clip: URL) throws {
        let output = try AVAudioFile(forWriting: clip, settings: audio.fileFormat.settings,
                                     commonFormat: .pcmFormatInt16, interleaved: true)
        defer { output.close() }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 16_000) else {
            throw CocoaError(.fileReadUnknown)
        }
        audio.framePosition = start
        var remaining = end - start
        while remaining > 0 {
            try Task.checkCancellation()
            let frames = AVAudioFrameCount(min(Int64(buffer.frameCapacity), remaining))
            try audio.read(into: buffer, frameCount: frames)
            guard buffer.frameLength > 0, buffer.frameLength <= frames else {
                throw RecordingError.invalid("전사할 음성을 끝까지 읽지 못했습니다. \(start)~\(end) 중 \(remaining) 프레임 남음")
            }
            try output.write(from: buffer)
            remaining -= Int64(buffer.frameLength)
        }
    }

    /// 길이·검사값·결과를 구간마다 한 번씩 덧붙인다. 기록 도중 종료되면 마지막 정상 구간까지 읽는다.
    private final class Journal {
        static let header = 4 + SHA256.Digest.byteCount
        let file: FileHandle
        var position: UInt64 = 0

        init?(_ url: URL) {
            let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
            guard fd >= 0 else { return nil }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1,
                  info.st_uid == geteuid(), fchmod(fd, 0o600) == 0 else { return nil }
        }

        func next(key: Data, start: Int64, target: Int64, tolerance: Int64) -> (Block, Int)? {
            guard let header = try? file.read(upToCount: Self.header), header.count == Self.header else { return nil }
            let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            guard size > 0, size + Self.header <= limit - Int(position),
                  let data = try? file.read(upToCount: size), data.count == size,
                  header.dropFirst(4).elementsEqual(SHA256.hash(data: data)),
                  let block = try? JSONDecoder().decode(Block.self, from: data),
                  block.key == key, block.start == start,
                  (target - tolerance...target + tolerance).contains(block.end), block.end > start,
                  block.segments.allSatisfy({ $0.start >= Double(start) / Double(rate) &&
                      $0.end >= $0.start && $0.end <= Double(block.end) / Double(rate) }) else { return nil }
            position += UInt64(size + Self.header)
            return (block, size + Self.header)
        }

        func append(_ data: Data) throws {
            // 이전 시도의 불완전한 꼬리나 입력이 달라진 결과를 교체한다.
            try file.truncate(atOffset: position)
            try file.seek(toOffset: position)
            var size = UInt32(data.count).bigEndian
            var header = withUnsafeBytes(of: &size) { Data($0) }
            header.append(contentsOf: SHA256.hash(data: data))
            try file.write(contentsOf: header)
            try file.write(contentsOf: data)
            try file.synchronize()
            position += UInt64(header.count + data.count)
        }
    }
}
