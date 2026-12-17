import Darwin
import Foundation
import zlib

/// ditto --keepParent가 저장한 단일 녹음 폴더만 읽는다. 압축 파일의 경로나 권한은 출력에 사용하지 않는다.
struct RecordingBackupZIP {
    let input: FileHandle
    let size: UInt64
    let folder: String
    private static let invalid = RecordingError.invalid("백업이 손상됐거나 지원하지 않는 ZIP 형식입니다. 백업과 현재 녹음은 유지했습니다.")
    private static let maximum: UInt64 = 32 * 1_024 * 1_024 * 1_024
    private static let blockSize = 128 * 1_024
    private static let companions = Set([".tracks.json", RecordingInfo.fileName, RecordingBookmarks.fileName,
                                         RecordingQuality.fileName, RecordingRanges.fileName, MeetingMemo.fileName,
                                         RecordingFavorite.fileName, ".meeting-project.json", MeetingCaptures.fileName,
                                         MeetingTransmissionLog.fileName] + MeetingDocuments.derivedNames)

    private struct Member {
        let path: Data
        let output: String?
        let offset: UInt64
        let compressed: UInt64
        let expanded: UInt64
        let crc: UInt32
        let method: UInt16
        let flags: UInt16
    }

    func extract(to stage: URL, capacity: UInt64) throws {
        let (start, end, count) = try directory()
        var offset = start
        var total: UInt64 = 0
        var members: [Member] = []
        var names = Set<String>()
        for _ in 0..<count {
            try Task.checkCancellation()
            let member = try readMember(at: &offset)
            guard offset <= end, member.expanded <= Self.maximum - total, member.compressed <= size else { throw Self.invalid }
            total += member.expanded
            if let name = member.output {
                guard names.insert(name.lowercased()).inserted else { throw Self.invalid }
            }
            members.append(member)
        }
        guard offset == end else { throw Self.invalid }
        guard total <= capacity else {
            throw RecordingError.invalid("백업을 복원할 여유 공간이 부족합니다. 저장 위치의 공간을 확보하세요.")
        }
        guard names.contains(where: { $0.hasSuffix(".m4a") }) else { throw Self.invalid }
        let fd = open(stage.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        members.sort { $0.offset < $1.offset }
        var pace = FileProcessingPace()
        for (index, member) in members.enumerated() {
            try Task.checkCancellation()
            let limit = index + 1 < members.count ? members[index + 1].offset : start
            let local = try read(at: member.offset, count: 30)
            let nameSize = Int(local.zip16(26))
            let dataStart = member.offset + UInt64(30 + nameSize) + UInt64(local.zip16(28))
            guard local.zip32(0) == 0x04034b50, local.zip16(6) == member.flags, local.zip16(8) == member.method,
                  dataStart + member.compressed <= limit, nameSize == member.path.count,
                  try read(at: member.offset + 30, count: nameSize) == member.path else { throw Self.invalid }
            try input.seek(toOffset: dataStart)
            let output = try member.output.map { name in
                let file = openat(fd, name, O_CREAT | O_WRONLY | O_NOFOLLOW | O_EXCL | O_CLOEXEC, 0o600)
                guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return FileHandle(fileDescriptor: file, closeOnDealloc: true)
            }
            defer { try? output?.close() }
            try decode(member, to: output, pace: &pace)
            try output?.synchronize()
        }
    }

    private func read(at offset: UInt64, count: Int) throws -> Data {
        guard offset <= size, UInt64(count) <= size - offset else { throw Self.invalid }
        if count == 0 { return Data() }
        try input.seek(toOffset: offset)
        guard let data = try input.read(upToCount: count), data.count == count else { throw Self.invalid }
        return data
    }

    /// 백업에는 ZIP 주석과 분할 볼륨이 없다. 4 GiB를 넘는 녹음은 ZIP64 위치와 길이를 사용한다.
    private func directory() throws -> (UInt64, UInt64, Int) {
        guard size >= 22, size <= Self.maximum else { throw Self.invalid }
        var end = size - 22
        let tail = try read(at: end, count: 22)
        guard tail.zip32(0) == 0x06054b50, tail.zip32(4) == 0, tail.zip16(8) == tail.zip16(10),
              tail.zip16(20) == 0 else { throw Self.invalid }
        var count = UInt64(tail.zip16(10)), length = UInt64(tail.zip32(12)), start = UInt64(tail.zip32(16))
        if end >= 20 {
            let locator = try read(at: end - 20, count: 20)
            if locator.zip32(0) == 0x07064b50 {
                guard locator.zip32(4) == 0, locator.zip32(16) == 1 else { throw Self.invalid }
                let position = locator.zip64(8)
                let record = try read(at: position, count: 56)
                guard record.zip32(0) == 0x06064b50, position + 56 == end - 20, record.zip64(4) == 44,
                      record.zip64(16) == 0, record.zip64(24) == record.zip64(32) else { throw Self.invalid }
                end = position
                count = record.zip64(32)
                length = record.zip64(40)
                start = record.zip64(48)
            }
        }
        guard (1...512).contains(count), start < end, length == end - start, length <= 4 * 1_024 * 1_024 else {
            throw Self.invalid
        }
        return (start, end, Int(count))
    }

    private func readMember(at offset: inout UInt64) throws -> Member {
        let header = try read(at: offset, count: 46)
        let flags = header.zip16(8), method = header.zip16(10)
        let nameSize = Int(header.zip16(28)), extraSize = Int(header.zip16(30))
        guard header.zip32(0) == 0x02014b50, flags & ~0x080e == 0, method == 0 || method == 8,
              header.zip16(34) == 0, (1...1_024).contains(nameSize) else { throw Self.invalid }
        let path = try read(at: offset + 46, count: nameSize)
        let extra = try read(at: offset + UInt64(46 + nameSize), count: extraSize)
        offset += UInt64(46 + nameSize + extraSize) + UInt64(header.zip16(32))
        guard let text = String(data: path, encoding: .utf8),
              text.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: ":\\"))) == nil else {
            throw Self.invalid
        }
        let parts = text.components(separatedBy: "/")
        guard parts.count == 2, parts[0] == folder, parts.allSatisfy({ $0 != "." && $0 != ".." }) else { throw Self.invalid }
        let name = parts[1]
        let kind = header.zip32(38) >> 16 & 0o170000
        guard name.isEmpty ? kind == 0o040000 : kind == 0o100000 else { throw Self.invalid }
        let output = Self.companions.contains(name) || MeetingCaptures.isCaptureFile(name) || (!name.hasPrefix(".") && name.lowercased().hasSuffix(".m4a"))
        if output && name.utf8.count > 255 { throw Self.invalid }
        var index = 0
        var zip64 = Data()
        while index + 4 <= extra.count {
            let length = Int(extra.zip16(index + 2))
            guard index + 4 + length <= extra.count else { throw Self.invalid }
            if extra.zip16(index) == 1 { zip64 = extra.subdata(in: index + 4..<index + 4 + length) }
            index += 4 + length
        }
        var cursor = 0
        func extended(_ value: UInt32) throws -> UInt64 {
            guard value == UInt32.max else { return UInt64(value) }
            guard cursor + 8 <= zip64.count else { throw Self.invalid }
            defer { cursor += 8 }
            return zip64.zip64(cursor)
        }
        let expanded = try extended(header.zip32(24))
        let compressed = try extended(header.zip32(20))
        let start = try extended(header.zip32(42))
        guard start < size, method != 0 || compressed == expanded else { throw Self.invalid }
        return Member(path: path, output: output ? name : nil, offset: start, compressed: compressed,
                      expanded: expanded, crc: header.zip32(16), method: method, flags: flags)
    }

    /// 압축 해제 중에도 실제 출력량을 검사한다. AppleDouble 등 부속 파일은 검사만 하고 쓰지 않는다.
    private func decode(_ member: Member, to output: FileHandle?, pace: inout FileProcessingPace) throws {
        var remaining = member.compressed, written: UInt64 = 0
        var crc: uLong = 0
        func emit(_ bytes: UnsafeRawBufferPointer) throws {
            try pace.checkpoint()
            guard UInt64(bytes.count) <= member.expanded - written else { throw Self.invalid }
            guard !bytes.isEmpty, let base = bytes.baseAddress else { return }
            crc = crc32(crc, base.assumingMemoryBound(to: Bytef.self), uInt(bytes.count))
            try output?.write(contentsOf: bytes)
            written += UInt64(bytes.count)
        }
        var stream = z_stream()
        var ended = member.method == 0
        if member.method == 8 {
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw Self.invalid
            }
        }
        defer { if member.method == 8 { inflateEnd(&stream) } }
        var buffer = [UInt8](repeating: 0, count: Self.blockSize)
        while remaining > 0 {
            try autoreleasepool {
                guard var chunk = try input.read(upToCount: Int(min(remaining, UInt64(Self.blockSize)))),
                      !chunk.isEmpty else { throw Self.invalid }
                remaining -= UInt64(chunk.count)
                if member.method == 0 { try chunk.withUnsafeBytes(emit); return }
                try chunk.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                    stream.next_in = raw.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_in = uInt(raw.count)
                    repeat {
                        let consumed = stream.avail_in
                        try buffer.withUnsafeMutableBytes { destination in
                            stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                            stream.avail_out = uInt(destination.count)
                            let status = inflate(&stream, Z_NO_FLUSH)
                            let count = destination.count - Int(stream.avail_out)
                            guard status == Z_STREAM_END || (status == Z_OK && (consumed > stream.avail_in || count > 0)) else {
                                throw Self.invalid
                            }
                            try emit(UnsafeRawBufferPointer(start: destination.baseAddress, count: count))
                            ended = status == Z_STREAM_END
                        }
                        if ended {
                            guard remaining == 0, stream.avail_in == 0 else { throw Self.invalid }
                            break
                        }
                    } while stream.avail_in > 0 || (remaining == 0 && stream.avail_out == 0)
                }
            }
        }
        guard ended, written == member.expanded, crc == member.crc else { throw Self.invalid }
    }
}

/// 고정 크기 헤더는 읽을 때 길이를 확인하고 가변 길이 필드는 접근 전에 범위를 검사한다.
private extension Data {
    func zip16(_ offset: Int) -> UInt16 { withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) } }
    func zip32(_ offset: Int) -> UInt32 { withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) } }
    func zip64(_ offset: Int) -> UInt64 { withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) } }
}
