import AVFoundation
import Testing
@testable import MeetingRecorder

struct RecordingProtectionTests {
    struct Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        var local: URL { root.appendingPathComponent("local", isDirectory: true) }
        var external: URL { root.appendingPathComponent("external", isDirectory: true) }
        var final: URL { external.appendingPathComponent("회의", isDirectory: true) }
        let audio = Data([1, 2, 3, 4])
        func prepare() throws -> RecordingDestination {
            try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
            let plan = try RecordingDestination(root: external, name: "회의", protectedRoot: local)
            try audio.write(to: plan.working.appendingPathComponent("전체.m4a"))
            try RecordingQuality().save(in: plan.working)
            return plan
        }
        func retry(_ item: SavedRecording) throws -> RecordingDestination {
            try RecordingDestination(retrying: item, protectedRoot: local, root: external,
                                     roots: [external], expected: .init(external))
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func publishAfterConfirmedCopy() async throws {
        let f = Fixture()
        defer { f.remove() }
        let plan = try f.prepare()
        #expect(plan.protected)
        let marker = try #require(try RecordingDestination.RetryTarget.read(in: plan.working))
        #expect(marker.available(in: [f.external]) == f.external)
        let original = try RecordingStore.recording(in: plan.working)
        #expect(!FileManager.default.fileExists(atPath: f.final.path))
        let published = try await plan.publish()
        #expect(published == f.final)
        #expect(try RecordingStore.recording(in: published).createdAt == original.createdAt)
        #expect(try Data(contentsOf: published.appendingPathComponent("전체.m4a")) == f.audio)
        #expect(try RecordingQuality.read(in: published) == RecordingQuality())
        #expect(try RecordingDestination.RetryTarget.read(in: published) == nil)
        #expect(!FileManager.default.fileExists(atPath: plan.working.path))
        let direct = try RecordingDestination(root: f.local, name: "다른 회의", protectedRoot: nil)
        #expect(!direct.protected)
        #expect(try RecordingDestination.RetryTarget.read(in: direct.working) == nil)
        #expect(try await direct.publish() == direct.working)
    }

    @Test func disconnectedOrReplacedDiskKeepsLocalRecording() async throws {
        let f = Fixture()
        defer { f.remove() }
        let plan = try f.prepare()
        let fm = FileManager.default
        try fm.moveItem(at: f.external, to: f.root.appendingPathComponent("offline", isDirectory: true))
        #expect(await RecordingDestination.estimate(root: f.external, microphone: true) == nil)
        await #expect(throws: (any Error).self) { try await plan.publish() }
        try fm.createDirectory(at: f.external, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await plan.publish() }
        #expect(try Data(contentsOf: plan.working.appendingPathComponent("전체.m4a")) == f.audio)
        #expect(try fm.contentsOfDirectory(atPath: f.external.path).isEmpty)
        #expect(try await RecordingStore(baseFolder: f.local).list().count == 1)
    }

    @Test func incompleteFinalCopyCannotRemoveTheLocalSource() async throws {
        let f = Fixture()
        defer { f.remove() }
        let plan = try f.prepare()
        await #expect(throws: RecordingError.self) {
            try await plan.publish { folder in
                try Data([1]).write(to: folder.appendingPathComponent("전체.m4a"), options: .atomic)
            }
        }
        #expect(try Data(contentsOf: plan.working.appendingPathComponent("전체.m4a")) == f.audio)
        #expect(try RecordingQuality.read(in: plan.working) != nil)
    }

    @Test func collisionAndPendingRecoveryKeepBothCopies() async throws {
        let f = Fixture()
        defer { f.remove() }
        let plan = try f.prepare()
        let fm = FileManager.default
        let recovery = plan.working.appendingPathComponent(RecordingJournal.directoryName, isDirectory: true)
        try fm.createDirectory(at: recovery, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await plan.publish() }
        #expect(!fm.fileExists(atPath: f.final.path))
        try fm.removeItem(at: recovery)
        try fm.createDirectory(at: f.final, withIntermediateDirectories: false)
        let original = f.final.appendingPathComponent("전체.m4a")
        try Data([7]).write(to: original)
        await #expect(throws: (any Error).self) { try await plan.publish() }
        #expect(try Data(contentsOf: original) == Data([7]))
        #expect(try Data(contentsOf: plan.working.appendingPathComponent("전체.m4a")) == f.audio)
        #expect(try fm.contentsOfDirectory(atPath: f.external.path).count == 1)
    }

    @Test func mountIdentityRequiresTheSameVolumeAndDirectory() throws {
        func identity(device: Int, inode: Int = 42, uuid: String? = "disk-A") throws -> RecordingDestination.Identity {
            var values: [String: Any] = ["volume": device, "inode": inode]
            values["uuid"] = uuid
            return try JSONDecoder().decode(RecordingDestination.Identity.self, from: JSONSerialization.data(withJSONObject: values))
        }
        let original = try identity(device: 10)
        #expect(try original.matchesAfterMount(identity(device: 11)))
        #expect(try !original.matchesAfterMount(identity(device: 10, uuid: "disk-B")))
        #expect(try !original.matchesAfterMount(identity(device: 11, inode: 43)))
        #expect(try !original.matchesAfterMount(identity(device: 10, uuid: nil)))
        let unknown = try identity(device: 10, uuid: nil)
        #expect(try !unknown.matchesAfterMount(identity(device: 11, uuid: nil)))
    }

    @Test func retryRejectsUnregisteredRootsAndAReplacementAtTheSamePath() throws {
        let f = Fixture()
        defer { f.remove() }
        let fm = FileManager.default
        let plan = try f.prepare()
        let item = try RecordingStore.recording(in: plan.working)
        let marker = try #require(try RecordingDestination.RetryTarget.read(in: item.folder))
        #expect(marker.available(in: [f.local]) == nil)
        #expect(throws: RecordingError.self) {
            try RecordingDestination(retrying: item, protectedRoot: f.local, root: f.external,
                                     roots: [], expected: marker.identity)
        }
        let disconnected = f.root.appendingPathComponent("offline", isDirectory: true)
        try fm.moveItem(at: f.external, to: disconnected)
        #expect(marker.available(in: [f.external]) == nil)
        try fm.createDirectory(at: f.external, withIntermediateDirectories: false)
        #expect(marker.available(in: [f.external]) == nil)
        // 대상 선택 후 디스크가 바뀐 경우와 잘못된 디스크가 이미 연결된 경우를 모두 확인한다.
        #expect(throws: RecordingError.self) {
            try RecordingDestination(retrying: item, protectedRoot: f.local, root: f.external,
                                     roots: [f.external], expected: marker.identity)
        }
        #expect(throws: RecordingError.self) { try f.retry(item) }
        #expect(try fm.contentsOfDirectory(atPath: f.external.path).isEmpty)
        try fm.removeItem(at: f.external)
        try fm.createSymbolicLink(at: f.external, withDestinationURL: disconnected)
        #expect(marker.available(in: [f.external]) == nil)
        #expect(throws: (any Error).self) { try f.retry(item) }
        #expect(try RecordingDestination.RetryTarget.read(in: item.folder) == marker)
        #expect(try Data(contentsOf: item.audio) == f.audio)
    }

    @Test func retryAfterRenameTransfersAllLocalChangesAndConsumesOnlyTheMarker() async throws {
        let f = Fixture()
        defer { f.remove() }
        let fm = FileManager.default
        let plan = try f.prepare()
        let marker = try #require(try RecordingDestination.RetryTarget.read(in: plan.working))
        let disconnected = f.root.appendingPathComponent("offline", isDirectory: true)
        try fm.moveItem(at: f.external, to: disconnected)
        await #expect(throws: (any Error).self) { try await plan.publish() }
        #expect(try RecordingDestination.RetryTarget.read(in: plan.working) == marker)
        let store = RecordingStore(baseFolder: f.local)
        let original = try RecordingStore.recording(in: plan.working)
        let renamed = try await store.rename(original, to: "시연 점검")
        let folder = renamed.folder
        #expect(try RecordingDestination.RetryTarget.read(in: folder) == marker)
        let memo = try MeetingMemo(text: "수정본 검토", tagInput: "#발표")
        try memo.save(for: renamed, replacing: MeetingMemo())
        let range = RecordingRange(name: "일정", start: 1, end: 4)
        _ = try RecordingRanges.updating(range, in: folder, duration: 5)
        let bookmark = RecordingBookmark(time: 2, note: "확인")
        try RecordingBookmarks.save([bookmark], in: folder)
        try MeetingProject.assign("설명회", in: folder)
        try MeetingTaskState(completed: ["준비"], exported: []).save(in: folder)
        try Data("[00:02] 확인".utf8).write(to: folder.appendingPathComponent(MeetingDocuments.transcriptName))
        try Data("## 결정 사항\n- 승인".utf8).write(to: folder.appendingPathComponent(MeetingDocuments.minutesName))
        try Data("[]".utf8).write(to: folder.appendingPathComponent(MeetingTransmissionLog.fileName))
        try Data("{}".utf8).write(to: folder.appendingPathComponent(MeetingMinutesHistory.fileName))
        let expected = try fm.contentsOfDirectory(atPath: folder.path)
            .filter { $0 != RecordingDestination.RetryTarget.fileName }
            .map { ($0, try Data(contentsOf: folder.appendingPathComponent($0))) }
        try fm.moveItem(at: disconnected, to: f.external)
        #expect(marker.available(in: [f.external]) == f.external)
        let retry = try f.retry(renamed)
        let published = try await retry.publish()
        #expect(published.lastPathComponent == renamed.title)
        #expect(!fm.fileExists(atPath: folder.path))
        #expect(try RecordingDestination.RetryTarget.read(in: published) == nil)
        #expect(try Set(fm.contentsOfDirectory(atPath: published.path)) == Set(expected.map { $0.0 }))
        for (name, content) in expected {
            #expect(try Data(contentsOf: published.appendingPathComponent(name)) == content)
        }
        let restored = try RecordingStore.recording(in: published)
        #expect(restored.audio.lastPathComponent == "시연 점검.m4a")
        #expect(restored.createdAt == original.createdAt)
        #expect(try MeetingMemo.load(in: published) == memo)
        #expect(try RecordingRanges.read(in: published) == [range])
        #expect(try RecordingBookmarks.read(in: published) == [bookmark])
    }

    @Test func retryNeverMovesUnknownFilesOrOverwritesExistingRecordings() async throws {
        let f = Fixture()
        defer { f.remove() }
        let fm = FileManager.default
        let item = try RecordingStore.recording(in: f.prepare().working)
        let retry = try f.retry(item)
        let extra = item.folder.appendingPathComponent("다른 자료.txt")
        try Data([42]).write(to: extra)
        await #expect(throws: RecordingError.self) { try await retry.publish() }
        #expect(try Data(contentsOf: extra) == Data([42]))
        #expect(try fm.contentsOfDirectory(atPath: f.external.path).isEmpty)
        try fm.removeItem(at: extra)
        try fm.createDirectory(at: f.final, withIntermediateDirectories: false)
        let existing = f.final.appendingPathComponent("전체.m4a")
        try Data([99]).write(to: existing)
        await #expect(throws: RecordingError.self) { try await retry.publish() }
        #expect(try Data(contentsOf: existing) == Data([99]))
        #expect(try Data(contentsOf: item.audio) == f.audio)
        #expect(try RecordingDestination.RetryTarget.read(in: item.folder) != nil)
    }

    @Test(arguments: [false, true])
    func retryRechecksLocalFilesAfterPublishingBeforeRemovingAnySource(addNewFile: Bool) async throws {
        let f = Fixture()
        defer { f.remove() }
        let item = try RecordingStore.recording(in: f.prepare().working)
        let retry = try f.retry(item)
        let marker = try #require(try RecordingDestination.RetryTarget.read(in: item.folder))
        let updated = addNewFile ? item.folder.appendingPathComponent(MeetingMemo.fileName) : item.audio
        let content = Data([4, 3, 2, 1])
        await #expect(throws: RecordingError.self) {
            try await retry.publish { _ in try content.write(to: updated, options: .atomic) }
        }
        #expect(try Data(contentsOf: updated) == content)
        #expect(try Data(contentsOf: item.audio) == (addNewFile ? f.audio : content))
        #expect(try RecordingQuality.read(in: item.folder) == RecordingQuality())
        #expect(try RecordingDestination.RetryTarget.read(in: item.folder) == marker)
        #expect(try Data(contentsOf: f.final.appendingPathComponent("전체.m4a")) == f.audio)
    }

    @Test func retryKeepsLocalFilesWhenTheTargetMarkerChangesDuringPublish() async throws {
        let f = Fixture()
        defer { f.remove() }
        let item = try RecordingStore.recording(in: f.prepare().working)
        let retry = try f.retry(item)
        let file = item.folder.appendingPathComponent(RecordingDestination.RetryTarget.fileName)
        let changed = try RecordingDestination.RetryTarget(path: f.root.path, identity: .init(f.root))
        let replacement = try JSONEncoder().encode(changed)
        await #expect(throws: RecordingError.self) {
            try await retry.publish { _ in try replacement.write(to: file, options: .atomic) }
        }
        #expect(try RecordingDestination.RetryTarget.read(in: item.folder) == changed)
        #expect(try Data(contentsOf: item.audio) == f.audio)
        #expect(try RecordingQuality.read(in: item.folder) == RecordingQuality())
    }

    @Test func retryRejectsUndocumentedAudioWhenTheMainFileIsMissing() async throws {
        let f = Fixture()
        defer { f.remove() }
        let folder = try f.prepare().working
        let other = folder.appendingPathComponent("다른 녹음.m4a")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("전체.m4a"), to: other)
        let item = try RecordingStore.recording(in: folder)
        await #expect(throws: RecordingError.self) { try await f.retry(item).publish() }
        #expect(try Data(contentsOf: other) == f.audio)
        #expect(try RecordingDestination.RetryTarget.read(in: folder) != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.external.path).isEmpty)
    }

    @Test(arguments: [true, false])
    func recoveryShelfResendsAfterMountIncludingLegacyRecordings(hasMarker: Bool) async throws {
        let f = Fixture()
        defer { f.remove() }
        let plan = try f.prepare()
        let fm = FileManager.default
        if !hasMarker { try fm.removeItem(at: plan.working.appendingPathComponent(RecordingDestination.RetryTarget.fileName)) }
        let offline = f.root.appendingPathComponent("offline", isDirectory: true)
        try fm.moveItem(at: f.external, to: offline)
        let roots: Set<URL> = [f.external, f.local]
        let disconnected = await RecoveryShelf.scan(roots: roots, protectedRoot: f.local)
        let item = try #require(disconnected.entries.first)
        #expect(item.recording != nil)
        #expect(item.bytes == f.audio.count)
        #expect((item.retry != nil) == hasMarker)
        #expect(disconnected.destinations(for: item).isEmpty)
        try fm.moveItem(at: offline, to: f.external)
        let connected = await RecoveryShelf.scan(roots: roots, protectedRoot: f.local)
        let selected = try #require(connected.entries.first)
        #expect(connected.destinations(for: selected) == [f.external])
        let saved = try await connected.perform(selected, to: f.external, roots: roots, protectedRoot: f.local)
        #expect(try Data(contentsOf: saved.appendingPathComponent("전체.m4a")) == f.audio)
        #expect(await RecoveryShelf.scan(roots: roots, protectedRoot: f.local).entries.isEmpty)
    }

    @Test func warningsEscalateOnlyOncePerStage() {
        var state = RecordingAlertState(now: 0)
        let alerts = [40, 29, 25, 9, 6, 4, 3, 1, 0, 2, 39, 8].map { state.updateDisk(minutes: $0) }
        #expect(alerts == [false, true, false, true, false, true, false, true, false, false, false, true])
    }

    @Test func qualityDetectsGapsAndQuietWhileIgnoringMute() {
        var meter = RecordingQualityMeter()
        meter.observe(microphone: false, start: 100, duration: 7, level: 0, muted: false)
        meter.observe(microphone: true, start: 100, duration: 9, level: 0, muted: true)
        meter.observe(microphone: false, start: 108, duration: 1, level: 0.2, muted: false)
        let report = meter.report(withMicrophone: true)
        #expect(report.events == [.init(kind: .quiet, microphone: false, start: 0, end: 7),
                                  .init(kind: .gap, microphone: false, start: 7, end: 8)])
        #expect(report.interruptions == 1)
        let clipped = report.clipped(from: 3, to: 6)
        #expect(clipped.interruptions == 0)
        #expect(clipped.events == [.init(kind: .quiet, microphone: false, start: 0, end: 3)])
    }

    @Test func qualityFlagsMissingInputAndBoundsDiagnosticStorage() {
        var meter = RecordingQualityMeter()
        for i in 0...2_000 {
            meter.observe(microphone: true, start: Double(i), duration: 0.5, level: 1, muted: false)
        }
        let report = meter.report(withMicrophone: true)
        #expect(report.truncated)
        #expect(report.events.count == RecordingQuality.limit)
        #expect(report.interruptions == 2_001)
        #expect(report.events.contains { !$0.microphone && $0.kind == .gap })
    }

    @Test func skipOnlyLongContinuousSilenceWithMargins() {
        var silence = PlaybackSilence()
        silence.observe(start: 0, end: 1.9, peak: 0)
        silence.observe(start: 1.9, end: 2.1, peak: 0.1)
        silence.observe(start: 2.1, end: 5, peak: 0.001)
        silence.observe(start: 8, end: 11, peak: 0)
        silence.close()
        #expect(silence.target(at: 0.4) == nil)
        #expect(silence.target(at: 2.2) == nil)
        #expect(silence.target(at: 3.3) == 4.75)
        #expect(silence.target(at: 4.75) == nil)
        #expect(silence.target(at: 6) == nil)
        #expect(silence.target(at: 9) == 10.75)
    }

    @Test func waveformCollectsSilenceWhileDecodingOnce() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000 * 5))
            pcm.frameLength = pcm.frameCapacity
            for i in 0..<Int(pcm.frameLength) { pcm.floatChannelData![0][i] = (16_000..<64_000).contains(i) ? 0 : 0.2 }
            try file.write(from: pcm)
        }
        let result = try await RecordingWaveform.analyze(url, duration: 5)
        #expect(result.peaks.count == 900)
        #expect(result.silence.target(at: 0.3) == nil)
        let target = try #require(result.silence.target(at: 2))
        #expect(abs(target - 3.75) < 0.03)
        #expect(result.silence.target(at: 4.25) == nil)
    }
}
