import AVFoundation
import CryptoKit
import Testing
@testable import MeetingRecorder

struct RecordingBackupRestoreTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("BackupRestore-\(UUID().uuidString)", isDirectory: true)
        var folder: URL { root.appendingPathComponent("기획 회의", isDirectory: true) }
        var audio: URL { folder.appendingPathComponent("전체.m4a") }
        var backups: RecordingBackups { RecordingBackups(folder: root.appendingPathComponent("백업", isDirectory: true)) }

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
            buffer.frameLength = buffer.frameCapacity
            for frame in 0..<Int(buffer.frameLength) {
                buffer.floatChannelData![0][frame] = 0.05 * sin(Float(frame) * 0.01)
            }
            let file = try AVAudioFile(forWriting: audio,
                settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
            try file.write(from: buffer)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
        func entry() async throws -> RecordingSpace.Entry {
            let listing = try await RecordingSpace.scan([], roots: [root])
            return try #require(listing.backups.first)
        }

        func originalsOnly() throws -> Bool {
            Set(try FileManager.default.contentsOfDirectory(atPath: root.path)) == ["기획 회의", "백업"]
        }
    }

    @Test @MainActor func restoreEditedKoreanRecordingWithoutReplacingEitherCopy() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let source = try RecordingStore.recording(in: f.folder)
        let full = try Data(contentsOf: source.audio)
        let memo = try MeetingMemo(text: "회의 원본", tagInput: "#보고")
        try memo.save(for: source, replacing: .init())
        let range = RecordingRange(name: "발표", start: 0.1, end: 1.5)
        _ = try RecordingRanges.updating(range, in: source.folder, duration: 2)
        let transcript = Data(repeating: 65, count: 1_048_576)
        try transcript.write(to: f.folder.appendingPathComponent(MeetingDocuments.transcriptName))
        try RecordingFavorite.set(true, for: source)
        let store = RecordingStore(baseFolder: f.root)
        let original = try RecordingStore.recording(in: f.folder)
        let trimmed = try await store.trim(original, start: 0.5, end: 1.25, includingTracks: false)
        let edited = try Data(contentsOf: trimmed.audio)
        let entry = try await f.entry()
        let zip = try entry.check(in: [f.root])
        let archive = try Data(contentsOf: zip)
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        let restored = try await library.restoreBackup(entry)
        #expect(library.selected == restored && library.items.count == 2)
        #expect(restored.title.contains("복원") && restored.folder != trimmed.folder)
        #expect(restored.favorite)
        #expect(try Data(contentsOf: restored.audio) == full)
        #expect(try Data(contentsOf: trimmed.audio) == edited)
        #expect(try Data(contentsOf: zip) == archive)
        #expect(try Data(contentsOf: restored.folder.appendingPathComponent(MeetingDocuments.transcriptName)) == transcript)
        #expect(try MeetingMemo.load(in: restored.folder) == memo)
        #expect(try RecordingRanges.read(in: restored.folder) == [range])
        let second = try await library.restoreBackup(entry)
        #expect(restored.folder != second.folder && library.items.count == 3)
        #expect(!library.isBusy)
    }

    @Test func restorePreservesTrackTimingAndEditIdentity() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let info = RecordingInfo(title: "편집본", audioFile: "전체.m4a", createdAt: Date(), mainOffset: 1.2,
                                 transcriptOutdated: true, editID: UUID())
        try JSONEncoder().encode(info).write(to: f.folder.appendingPathComponent(RecordingInfo.fileName))
        _ = try f.backups.create(for: f.folder)
        let entry = try await f.entry()
        let restored = try await RecordingBackupRestore.restore(entry, roots: [f.root])
        #expect(restored.createdAt == info.createdAt && restored.editID == info.editID)
        #expect(restored.mainOffset == info.mainOffset && restored.transcriptOutdated)
        #expect(restored.folder.lastPathComponent == restored.title)
    }

    @Test func restoreChecksAvailableSpaceRootAndArchiveSnapshot() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let archive = try f.backups.create(for: f.folder)
        let entry = try await f.entry()
        await #expect(throws: RecordingError.self) {
            try await RecordingBackupRestore.restore(entry, roots: [f.root], capacity: { _ in 64 * 1_024 * 1_024 + 1 })
        }
        await #expect(throws: RecordingError.self) { try await RecordingBackupRestore.restore(entry, roots: []) }
        let old = try Data(contentsOf: archive)
        try old.write(to: archive, options: .atomic)
        await #expect(throws: RecordingError.self) { try await RecordingBackupRestore.restore(entry, roots: [f.root]) }
        #expect(try f.originalsOnly())
        #expect(try Data(contentsOf: archive) == old)
    }

    @Test @MainActor func cancellationAndMemoryPressureDoNotPublishOrBlockTheLibrary() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let archive = try f.backups.create(for: f.folder)
        let entry = try await f.entry()
        let library = RecordingLibrary(baseFolder: f.root, automaticMaintenance: false, playbackMuted: true)
        await library.refresh()
        library.setMemoryPressure(true)
        #expect(!library.canRestoreBackup)
        await #expect(throws: RecordingError.self) { try await library.restoreBackup(entry) }
        library.setMemoryPressure(false)
        let work = Task { @MainActor in try await library.restoreBackup(entry) }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(library.canRestoreBackup && !library.isBusy && library.items.count == 1)
        #expect(try f.originalsOnly())
        #expect(try entry.check(in: [f.root]) == archive)
    }

    @Test func brokenCRCLeavesNoVisibleRecordingAndKeepsBackup() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let archive = try f.backups.create(for: f.folder)
        var bytes = try Data(contentsOf: archive)
        let signature = Data([0x50, 0x4b, 0x01, 0x02])
        let record = try #require(bytes.range(of: signature, options: .backwards))
        bytes[record.lowerBound + 16] ^= 0xff
        try bytes.write(to: archive)
        let entry = try await f.entry()
        await #expect(throws: RecordingError.self) { try await RecordingBackupRestore.restore(entry, roots: [f.root]) }
        #expect(try f.originalsOnly())
        #expect(try Data(contentsOf: archive) == bytes)
    }

    @Test func ZIP64StoredMemberAndUnsafeEntries() throws {
        let f = try Fixture()
        defer { f.remove() }
        let out = f.root.appendingPathComponent("stage", isDirectory: true)
        let file = f.root.appendingPathComponent("zip64.zip")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: false)
        func extract(_ name: String, symlink: Bool = false, expanded: UInt64 = 9) throws {
            let zip = Self.archive(path: name, symlink: symlink, expanded: expanded)
            try zip.write(to: file)
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            try RecordingBackupZIP(input: input, size: UInt64(zip.count), folder: "회의")
                .extract(to: out, capacity: UInt64.max)
        }
        for name in ["회의/../다른.m4a", "다른 회의/전체.m4a", "회의/하위/전체.m4a", "/절대경로.m4a",
                     "회의/..\\경로.m4a", "회의/이름\u{0}.m4a"] {
            #expect(throws: RecordingError.self) { try extract(name) }
        }
        #expect(throws: RecordingError.self) { try extract("회의/링크.m4a", symlink: true) }
        #expect(throws: RecordingError.self) { try extract("회의/과다.m4a", expanded: .max) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        try extract("회의/전체.m4a")
        #expect(try Data(contentsOf: out.appendingPathComponent("전체.m4a")) == Data("123456789".utf8))
        #expect(throws: (any Error).self) { try extract("회의/전체.m4a") }
    }

    /// 실제 4 GiB 파일을 만들지 않고 ZIP64의 크기·위치 필드를 검증한다.
    private static func archive(path: String, symlink: Bool, expanded: UInt64) -> Data {
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func short(_ number: UInt16) { add(number) }
        func word(_ number: UInt32) { add(number) }
        func long(_ number: UInt64) { add(number) }
        let name = Data(path.utf8)
        word(0x04034b50); short(45); short(0); short(0); word(0); word(0xcbf43926)
        word(9); word(9); short(UInt16(name.count)); short(0)
        data.append(name); data.append(contentsOf: "123456789".utf8)
        let start = UInt64(data.count)
        word(0x02014b50); short(0x032d); short(45); short(0); short(0); word(0); word(0xcbf43926)
        word(.max); word(.max); short(UInt16(name.count)); short(28); short(0); short(0); short(0)
        word((symlink ? 0o120777 : 0o100600) << 16); word(.max); data.append(name)
        short(1); short(24); long(expanded); long(9); long(0)
        let end = UInt64(data.count)
        word(0x06064b50); long(44); short(45); short(45); word(0); word(0)
        long(1); long(1); long(end - start); long(start)
        word(0x07064b50); word(0); long(end); word(1)
        word(0x06054b50); word(0); short(.max); short(.max); word(.max); word(.max); short(0)
        return data
    }
}

extension RecordingProtectionTests {
    @Test(arguments: [false, true])
    func checksumProtectsAgainstSameSizeChangesWithMatchingTimestamps(retry: Bool) async throws {
        let f = Fixture()
        defer { f.remove() }
        let plan = try f.prepare()
        let original = try RecordingStore.recording(in: plan.working)
        let source = Data(repeating: 0xab, count: 786_433)
        try source.write(to: original.audio)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: original.audio.path)
        let file = try #require(RecordingSpace.File(original.audio))
        #expect(try file.checksum() == SHA256.hash(data: source))
        let destination = retry ? try f.retry(original) : plan
        await #expect(throws: RecordingError.self) {
            try await destination.publish { folder in
                let target = (retry ? plan.working : folder).appendingPathComponent("전체.m4a")
                let before = RecordingSpace.File(target)
                let output = try FileHandle(forWritingTo: target)
                try output.seek(toOffset: 786_432)
                try output.write(contentsOf: Data([0xcd]))
                try output.close()
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
                #expect(RecordingSpace.File(target) == before)
            }
        }
        #expect(RecordingSpace.File(original.audio) == file)
        #expect(try Data(contentsOf: original.audio).last == (retry ? 0xcd : 0xab))
        #expect(try RecordingQuality.read(in: plan.working) != nil)
        #expect(try RecordingDestination.RetryTarget.read(in: plan.working) != nil)
    }
}
