import CryptoKit
import Darwin
import Foundation

/// 해시 첫 바이트가 가리키는 파일 하나만 사용한다. 충돌하면 새 분석으로 교체하므로
/// 디렉터리 목록을 읽거나 별도 정리 작업을 실행하지 않아도 최대 256개로 유지된다.
struct WaveformCache: Sendable {
    static let standard: Self? = {
        guard !LaunchMode.isCheck,
              let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return Self(directory: root.appendingPathComponent("local.cothe.MeetingRecorder.Waveforms", isDirectory: true))
    }()
    let directory: URL
    private static let binLimit = 1_024
    private static let digestSize = SHA256.Digest.byteCount
    static let byteLimit = 2 * digestSize + binLimit * 4 + PlaybackSilence.rangeLimit * 16

    private struct Key: Equatable {
        let signature: Data
        let bins: Int
        let duration: Double
        var name: String { String(format: "waveform-%02x.bin", signature[0]) }

        init?(_ recording: SavedRecording, duration: Double, bins: Int) {
            var file = stat()
            guard (1...binLimit).contains(bins), duration.isFinite, duration > 0,
                  lstat(recording.audio.path, &file) == 0, file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  file.st_size > 0 else { return nil }
            let modified = file.st_mtimespec, changed = file.st_ctimespec
            let stamp = "v1 \(file.st_dev) \(file.st_ino) \(file.st_size) " +
                "\(modified.tv_sec) \(modified.tv_nsec) \(changed.tv_sec) \(changed.tv_nsec) " +
                "\(recording.editID?.uuidString ?? "-") \(recording.mainOffset.bitPattern) \(duration.bitPattern) \(bins)"
            signature = Data(SHA256.hash(data: Data(stamp.utf8)))
            self.bins = bins
            self.duration = duration
        }
    }

    func resolve(_ recording: SavedRecording, duration: Double, bins: Int,
                 analyze: () async throws -> RecordingWaveform.Analysis) async throws -> RecordingWaveform.Analysis {
        try Task.checkCancellation()
        guard let key = Key(recording, duration: duration, bins: bins) else { return try await analyze() }
        let hit = try? read(key)
        let result: RecordingWaveform.Analysis
        if let hit { result = hit }
        else { result = try await analyze() }
        try Task.checkCancellation()
        // 편집이나 파일 교체가 분석과 겹쳤을 때 이전 음원의 무음 구간을 사용하지 않는다.
        guard Key(recording, duration: duration, bins: bins) == key else { throw CancellationError() }
        if hit == nil { try? write(result, for: key) }
        return result
    }

    private var safeDirectory: Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) &&
            info.st_uid == geteuid() && info.st_mode & 0o022 == 0
    }

    private static func regular(_ info: stat) -> Bool {
        info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_uid == geteuid() && info.st_nlink == 1
    }

    /// 파일 구성은 키 32바이트, Float 진폭, Double 시작·끝 쌍, SHA-256 검사값 순서다.
    private func read(_ key: Key) throws -> RecordingWaveform.Analysis? {
        guard safeDirectory else { return nil }
        let descriptor = open(directory.appendingPathComponent(key.name).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, Self.regular(info),
              info.st_size <= Self.byteLimit, info.st_size >= 2 * Self.digestSize + key.bins * 4,
              try handle.read(upToCount: Self.digestSize) == key.signature else { return nil }
        let remaining = Int(info.st_size) - Self.digestSize
        let intervalBytes = remaining - Self.digestSize - key.bins * 4
        guard intervalBytes.isMultiple(of: 16), intervalBytes / 16 <= PlaybackSilence.rangeLimit,
              let bytes = try handle.read(upToCount: remaining + 1), bytes.count == remaining else { return nil }
        let payload = bytes.dropLast(Self.digestSize)
        var digest = SHA256()
        digest.update(data: key.signature)
        digest.update(data: payload)
        guard bytes.suffix(Self.digestSize).elementsEqual(digest.finalize()) else { return nil }
        return payload.withUnsafeBytes { raw -> RecordingWaveform.Analysis? in
            var peaks = [Float]()
            peaks.reserveCapacity(key.bins)
            for index in 0..<key.bins {
                let bits = raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
                let value = Float(bitPattern: UInt32(littleEndian: bits))
                guard value.isFinite, (0...1).contains(value) else { return nil }
                peaks.append(value)
            }
            var ranges = [Range<Double>]()
            func time(_ offset: Int) -> Double {
                let bits = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                return Double(bitPattern: UInt64(littleEndian: bits))
            }
            for offset in stride(from: key.bins * 4, to: raw.count, by: 16) {
                let start = time(offset), end = time(offset + 8)
                guard start >= (ranges.last?.upperBound ?? 0), start < end, end <= key.duration else { return nil }
                ranges.append(start..<end)
            }
            return RecordingWaveform.Analysis(peaks: peaks, silence: PlaybackSilence(ranges: ranges))
        }
    }

    private func write(_ analysis: RecordingWaveform.Analysis, for key: Key) throws {
        guard analysis.peaks.count == key.bins, analysis.silence.ranges.count <= PlaybackSilence.rangeLimit else { return }
        var bytes = key.signature
        bytes.reserveCapacity(2 * Self.digestSize + key.bins * 4 + analysis.silence.ranges.count * 16)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        for peak in analysis.peaks { append(peak.bitPattern) }
        for range in analysis.silence.ranges {
            append(range.lowerBound.bitPattern)
            append(range.upperBound.bitPattern)
        }
        let digest = SHA256.hash(data: bytes)
        bytes.append(contentsOf: digest)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard safeDirectory else { return }
        let file = directory.appendingPathComponent(key.name)
        var info = stat()
        guard lstat(file.path, &info) == 0 ? Self.regular(info) : errno == ENOENT else { return }
        try bytes.write(to: file, options: .atomic)
    }
}
