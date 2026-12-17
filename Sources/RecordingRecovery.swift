import AVFoundation
import Darwin

/// M4A의 종료 처리와 독립적인 append-only PCM 기록. 완전한 마지막 버퍼까지 복구한다.
/// AudioSink.queue에서 사용한다. 임시 원본은 48kHz/16bit, 두 입력 합계 약 1GB/시간이다.
final class RecordingJournal {
    static let directoryName = ".recording-recovery"
    static let names = [("시스템", 2), ("마이크", 1)]
    static let magic: UInt32 = 0x3152434D // MCR1, little endian
    let directory: URL
    private let lease: RecordingRecoveryLease
    private var files: [String: FileHandle] = [:]
    private var lastSync = ProcessInfo.processInfo.systemUptime

    init(folder: URL) throws {
        directory = folder.appendingPathComponent(Self.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lease = try RecordingRecoveryLease(directory: directory)
    }

    func append(_ sample: CMSampleBuffer, microphone: Bool) throws {
        let (name, channels) = Self.names[microphone ? 1 : 0]
        guard let asbd = sample.formatDescription?.audioStreamBasicDescription,
              asbd.mSampleRate == 48_000, asbd.mChannelsPerFrame == channels,
              asbd.mBitsPerChannel == 32, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              sample.presentationTimeStamp.seconds.isFinite,
              sample.numSamples > 0, sample.numSamples <= 480_000 else {
            throw RecordingError.invalid("복구용 오디오 형식이 올바르지 않습니다.")
        }
        let file: FileHandle
        if let existing = files[name] { file = existing }
        else {
            let url = directory.appendingPathComponent(name + ".pcm")
            // 기존 복구 원본을 덮어쓰지 않는다.
            try Data().write(to: url, options: .withoutOverwriting)
            file = try FileHandle(forWritingTo: url)
            files[name] = file
        }
        var record = Data()
        record.reserveCapacity(20 + sample.numSamples * channels * 2)
        record.appendLittleEndian(Self.magic)
        record.appendLittleEndian(UInt32(channels))
        record.appendLittleEndian(UInt32(sample.numSamples))
        record.appendLittleEndian(sample.presentationTimeStamp.seconds.bitPattern)
        try sample.withAudioBufferList { buffers, _ in
            guard buffers.count == channels,
                  buffers.allSatisfy({ $0.mData != nil && Int($0.mDataByteSize) >= sample.numSamples * 4 }) else {
                throw RecordingError.invalid("복구용 오디오 버퍼를 읽지 못했습니다.")
            }
            let sources = buffers.map { $0.mData!.assumingMemoryBound(to: Float.self) }
            record.count += sample.numSamples * channels * 2
            record.withUnsafeMutableBytes { raw in
                for frame in 0..<sample.numSamples {
                    for channel in 0..<channels {
                        let value = sources[channel][frame]
                        let scaled = value.isFinite ? min(max(value * 32768, -32768), 32767) : 0
                        raw.storeBytes(of: Int16(scaled).littleEndian,
                            toByteOffset: 20 + (frame * channels + channel) * 2, as: Int16.self)
                    }
                }
            }
        }
        // 한 버퍼의 헤더와 음성을 같이 쓴다. 중간에서 죽으면 불완전한 꼬리만 제외한다.
        try file.write(contentsOf: record)
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastSync >= 1 {
            try synchronize()
        }
    }

    func synchronize() throws {
        for file in files.values { try file.synchronize() }
        lastSync = ProcessInfo.processInfo.systemUptime
    }

    func finish() throws {
        for file in files.values { try file.synchronize(); try file.close() }
        files.removeAll()
    }

    func complete(tracks: [Track], folder: URL) throws {
        try RecordingRecovery.saveOffsets(tracks, in: folder)
        try RecordingRecovery.commit(directory: directory, folder: folder,
            outputs: tracks.map(\.url) + [folder.appendingPathComponent("전체.m4a")])
    }
}

/// OS가 프로세스 종료 시 자동 해제한다. 다른 실행 중 앱의 녹음이나 복구는 건드리지 않는다.
final class RecordingRecoveryLease {
    private let descriptor: Int32
    init(directory: URL) throws {
        let path = directory.appendingPathComponent("lock").path
        let existing = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        descriptor = existing >= 0 ? existing : open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw RecordingError.invalid("복구 잠금 파일을 확인할 수 없습니다.")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
    deinit { flock(descriptor, LOCK_UN); close(descriptor) }
}

enum RecordingRecovery {
    struct Result {
        var folders: [URL] = []
        var errors: [String] = []
        var failures: [URL: String] = [:]
    }

    static func recover(in roots: [URL]) async -> Result {
        var result = Result()
        for root in Set(roots) {
            do {
                let folders = try FileManager.default.contentsOfDirectory(at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
                for folder in folders {
                    let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                    do {
                        try DocumentTransaction.repair(in: folder)
                        if let restored = try await recoverDestination(folder) { result.folders.append(restored) }
                    } catch {
                        result.errors.append("\(folder.lastPathComponent): \(error.localizedDescription)")
                        result.failures[folder.resolvingSymlinksInPath().standardizedFileURL] = error.localizedDescription
                    }
                }
            } catch {
                // 존재하지 않는 과거 저장 위치는 일반 목록 조회와 마찬가지로 건너뛴다.
                audioLog.error("복구 폴더 조회 실패: \(error.localizedDescription, privacy: .public)")
            }
        }
        return result
    }

    /// 성공한 뒤에만 원본을 지운다. 변환·합치기·교체 중 종료돼도 다음 실행에서 재시도한다.
    static func recover(folder: URL) async throws -> Bool {
        try await recoverDestination(folder) != nil
    }

    static func isPending(in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(RecordingJournal.directoryName).path)
    }

    static func recoverDestination(_ original: URL, to alternate: URL? = nil,
                                   expected: RecoveryShelf.Entry? = nil) async throws -> URL? {
        let fm = FileManager.default
        // 완료 표시(디렉터리 이름 변경) 뒤 청소 중 종료됐던 파일도 정리한다.
        let completed = original.appendingPathComponent(RecordingJournal.directoryName + "-complete")
        if fm.fileExists(atPath: completed.path) { try? fm.removeItem(at: completed) }
        guard isPending(in: original) else { return nil }
        let folder = original.resolvingSymlinksInPath().standardizedFileURL
        let directory = folder.appendingPathComponent(RecordingJournal.directoryName, isDirectory: true)
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { return nil }
        let lease: RecordingRecoveryLease
        do { lease = try RecordingRecoveryLease(directory: directory) }
        catch let error as POSIXError where error.code == .EWOULDBLOCK { return nil }
        defer { withExtendedLifetime(lease) {} }
        let source = try RecoveryShelf.Entry.interrupted(folder)
        if let expected, source != expected { throw RecoveryShelf.changed }
        // 이미 편집한 녹음은 별도 폴더에 복구한다. 변환 중에는 원본의 위치를 바꾸지 않는다.
        let edited = fm.fileExists(atPath: folder.appendingPathComponent(RecordingInfo.fileName).path)
        if alternate != nil || edited {
            return try await recoverSeparately(source, in: alternate ?? folder.deletingLastPathComponent(), edited: edited)
        }
        let stage = directory.appendingPathComponent("export", isDirectory: true)
        if fm.fileExists(atPath: stage.path) { try fm.removeItem(at: stage) }
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let stageID = try RecordingDestination.Identity(stage)
        defer {
            if (try? RecordingDestination.Identity(stage)) == stageID { try? fm.removeItem(at: stage) }
        }
        let tracks = try await render(directory: directory, into: stage)
        let outputs = tracks.map(\.url) + [stage.appendingPathComponent("전체.m4a")]
        guard try RecordingDestination.Identity(stage) == stageID, try RecoveryShelf.Entry.interrupted(folder) == source,
              !fm.fileExists(atPath: folder.appendingPathComponent(RecordingInfo.fileName).path) else {
            throw RecoveryShelf.changed
        }
        for output in outputs {
            let destination = folder.appendingPathComponent(output.lastPathComponent)
            guard rename(output.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        try saveOffsets(tracks, in: folder)
        try commit(directory: directory, folder: folder,
                   outputs: outputs.map { folder.appendingPathComponent($0.lastPathComponent) })
        return folder
    }

    private static func render(directory: URL, into stage: URL) async throws -> [Track] {
        let fm = FileManager.default
        var tracks: [Track] = []
        for (name, channels) in RecordingJournal.names {
            let source = directory.appendingPathComponent(name + ".pcm")
            guard fm.fileExists(atPath: source.path) else { continue }
            guard RecordingSpace.File(source) != nil else { throw RecoveryShelf.changed }
            let output = stage.appendingPathComponent(name + ".m4a")
            if let track = try await exportTrack(source: source, channels: channels, output: output) {
                tracks.append(track)
            }
        }
        guard !tracks.isEmpty else {
            // 복구 가능한 완전한 버퍼가 없다. 자동 삭제하지 않아 수동 확인이 가능하다.
            throw RecordingError.invalid("복구 가능한 음성 버퍼가 없습니다. 복구 원본은 보관했습니다.")
        }
        let mixed = stage.appendingPathComponent("전체.m4a")
        try await Mixer.mix(tracks, to: mixed)
        return tracks
    }

    /// CAF와 M4A를 모두 대상 디스크에서 만든다. 원래 디스크의 여유 공간이 부족해도 재시도할 수 있다.
    private static func recoverSeparately(_ source: RecoveryShelf.Entry, in target: URL, edited: Bool) async throws -> URL {
        let fm = FileManager.default
        let root = target.resolvingSymlinksInPath().standardizedFileURL
        let folder = source.folder
        let markers = [RecordingInfo.fileName, "전체.m4a", "시스템.m4a", "마이크.m4a"]
        guard root.path != folder.path, !root.path.hasPrefix(folder.path + "/"),
              !isPending(in: root), !root.pathComponents.contains(RecordingJournal.directoryName),
              !markers.contains(where: { fm.fileExists(atPath: root.appendingPathComponent($0).path) }) else {
            throw RecordingError.invalid("개별 녹음 폴더 밖에서 복구할 위치를 선택하세요.")
        }
        let directory = folder.appendingPathComponent(RecordingJournal.directoryName, isDirectory: true)
        let targetID = try RecordingDestination.Identity(root)
        let id = UUID().uuidString
        let stage = root.appendingPathComponent(".recovering-\(id)", isDirectory: true)
        let prefix = String(folder.lastPathComponent.prefix(32))
        let name = prefix.utf8.count <= 160 ? prefix : "녹음"
        let destination = root.appendingPathComponent("\(name)-복구-\(id.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stageID = try RecordingDestination.Identity(stage)
        defer {
            if (try? RecordingDestination.Identity(stage)) == stageID { try? fm.removeItem(at: stage) }
        }
        let tracks = try await render(directory: directory, into: stage)
        try saveOffsets(tracks, in: stage)
        if !edited {
            for name in [RecordingBookmarks.fileName, RecordingQuality.fileName, RecordingRanges.fileName,
                         RecordingFavorite.fileName, MeetingMemo.fileName] {
                let original = folder.appendingPathComponent(name)
                if RecordingSpace.File(original) != nil {
                    try RecordingInfo.readMetadata(original).write(to: stage.appendingPathComponent(name), options: .withoutOverwriting)
                }
            }
            // 캡처 명세가 손상돼도 음성 복구는 계속한다. 원래 폴더의 이미지는 그대로 남는다.
            do { try MeetingCaptures.copy(from: folder, to: stage) }
            catch { audioLog.error("캡처 복사 실패: \(error.localizedDescription, privacy: .public)") }
        }
        let files = try fm.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil)
        let saved = try files.map { url -> RecordingSpace.File in
            guard let file = RecordingSpace.File(url), file.bytes > 0 else { throw RecoveryShelf.changed }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.synchronize()
            return file
        }
        try RecordingDestination.syncDirectory(stage)
        guard try RecordingDestination.Identity(root) == targetID, try RecordingDestination.Identity(stage) == stageID,
              try RecoveryShelf.Entry.interrupted(folder) == source else { throw RecoveryShelf.changed }
        guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try RecordingDestination.syncDirectory(root)
        guard try RecordingDestination.Identity(root) == targetID, try RecordingDestination.Identity(destination) == stageID,
              try RecoveryShelf.Entry.interrupted(folder) == source else { throw RecoveryShelf.changed }
        for file in saved {
            guard let copy = RecordingSpace.File(destination.appendingPathComponent(file.url.lastPathComponent)),
                  copy.number == file.number, copy.bytes == file.bytes, copy.modified == file.modified else {
                throw RecoveryShelf.changed
            }
        }
        do { try finishJournal(directory) }
        catch {
            throw RecordingError.invalid("복구한 파일을 \(destination.path)에 저장했습니다. 복구 원본을 정리하지 못했습니다. \(error.localizedDescription)")
        }
        return destination
    }

    static func restoreTrack(name: String, channels: Int, directory: URL, destination: URL,
                             expectedFrames: Int64) async throws -> Track {
        let output = directory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: output) }
        let source = directory.appendingPathComponent(name + ".pcm")
        guard let track = try await exportTrack(source: source, channels: channels, output: output,
                                                expectedFrames: expectedFrames) else {
            throw RecordingError.invalid("복구할 음성이 없습니다.")
        }
        guard rename(output.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Track(url: destination, startTime: track.startTime)
    }

    private static func exportTrack(source: URL, channels: Int, output: URL, expectedFrames: Int64? = nil) async throws -> Track? {
        let caf = output.deletingPathExtension().appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: caf) }
        guard let start = try await Task.detached(priority: .utility, operation: {
            try decode(source: source, to: caf, channels: channels, expectedFrames: expectedFrames)
        }).value else { return nil }
        try await Mixer.mix([Track(url: caf, startTime: start)], to: output)
        return Track(url: output, startTime: start)
    }

    /// 청소 도중 죽어도 일부 남은 원본으로 완성된 녹음을 덮어쓰지 않도록 먼저 원자적으로 완료 처리한다.
    static func commit(directory: URL, folder: URL, outputs: [URL]) throws {
        for url in outputs + [folder.appendingPathComponent(".tracks.json")] {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.synchronize()
        }
        try finishJournal(directory)
    }

    private static func finishJournal(_ directory: URL) throws {
        let completed = directory.deletingLastPathComponent().appendingPathComponent(RecordingJournal.directoryName + "-complete")
        try FileManager.default.moveItem(at: directory, to: completed)
        try? FileManager.default.removeItem(at: completed)
    }

    static func saveOffsets(_ tracks: [Track], in folder: URL) throws {
        guard let origin = tracks.map(\.startTime).min() else { return }
        let offsets = Dictionary(uniqueKeysWithValues: tracks.map {
            ($0.url.lastPathComponent, CMTimeSubtract($0.startTime, origin).seconds)
        })
        try JSONEncoder().encode(offsets).write(to: folder.appendingPathComponent(".tracks.json"), options: .atomic)
    }

    /// 각 레코드: magic(4), 채널(4), 프레임(4), host time Double(8), interleaved Int16 PCM.
    /// 마지막 레코드가 쓰다 만 상태이면 앞의 완전한 레코드까지만 사용한다.
    static func decode(source: URL, to output: URL, channels: Int, expectedFrames: Int64? = nil) throws -> CMTime? {
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: AVAudioChannelCount(channels))!
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let destination = try AVAudioFile(forWriting: output, settings: settings)
        var origin: Double?
        var written: Int64 = 0
        var received: Int64 = 0
        while try autoreleasepool(invoking: {
            guard let header = try reader.readExactly(20) else { return false }
            let magic: UInt32 = header.integer(at: 0)
            let storedChannels: UInt32 = header.integer(at: 4)
            let count: UInt32 = header.integer(at: 8)
            let bits: UInt64 = header.integer(at: 12)
            let time = Double(bitPattern: bits)
            guard magic == RecordingJournal.magic, storedChannels == channels,
                  count > 0, count <= 480_000, time.isFinite, time >= 0 else {
                throw RecordingError.invalid("복구 원본의 오디오 헤더가 손상되었습니다.")
            }
            guard let payload = try reader.readExactly(Int(count) * channels * 2) else { return false }
            received += Int64(count)
            if origin == nil { origin = time }
            let position = ((time - origin!) * 48_000).rounded()
            guard position.isFinite, position >= 0, position < Double(Int64.max / 2) else {
                throw RecordingError.invalid("복구 원본의 녹음 시각이 올바르지 않습니다.")
            }
            let frame = Int64(position)
            // 입력이 잠시 끊겼던 구간은 무음으로 유지한다. 비정상적인 큰 간격은 원본 보관 후 실패한다.
            guard frame - written <= 48_000 * 60 * 60 else {
                throw RecordingError.invalid("복구 원본에 1시간을 넘는 입력 공백이 있습니다.")
            }
            while written < frame {
                let gap = AVAudioFrameCount(min(frame - written, 48_000))
                let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: gap)!
                silence.frameLength = gap
                for channel in 0..<channels { memset(silence.floatChannelData![channel], 0, Int(gap) * 4) }
                try destination.write(from: silence)
                written += Int64(gap)
            }
            let skip = Int(min(max(written - frame, 0), Int64(count)))
            let frames = Int(count) - skip
            guard frames > 0 else { return true }
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            pcm.frameLength = AVAudioFrameCount(frames)
            payload.withUnsafeBytes { raw in
                for index in 0..<frames {
                    for channel in 0..<channels {
                        let offset = ((index + skip) * channels + channel) * 2
                        let value = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                        pcm.floatChannelData![channel][index] = Float(value) / 32768
                    }
                }
            }
            try destination.write(from: pcm)
            written += Int64(frames)
            return true
        }) {}
        if let expectedFrames, received != expectedFrames {
            throw RecordingError.invalid("복구 원본에서 일부 버퍼를 읽지 못했습니다.")
        }
        return origin.map { CMTime(seconds: $0, preferredTimescale: 1_000_000_000) }
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var value = value.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
    func integer<T: FixedWidthInteger>(at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

private extension FileHandle {
    func readExactly(_ count: Int) throws -> Data? {
        var result = Data()
        while result.count < count {
            guard let part = try read(upToCount: count - result.count), !part.isEmpty else { return nil }
            result.append(part)
        }
        return result
    }
}
