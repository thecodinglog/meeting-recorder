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
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func publishAfterConfirmedCopy() async throws {
        let f = Fixture()
        defer { f.remove() }
        let plan = try f.prepare()
        #expect(plan.protected)
        let original = try RecordingStore.recording(in: plan.working)
        #expect(!FileManager.default.fileExists(atPath: f.final.path))
        let published = try await plan.publish()
        #expect(published == f.final)
        #expect(try RecordingStore.recording(in: published).createdAt == original.createdAt)
        #expect(try Data(contentsOf: published.appendingPathComponent("전체.m4a")) == f.audio)
        #expect(try RecordingQuality.read(in: published) == RecordingQuality())
        #expect(!FileManager.default.fileExists(atPath: plan.working.path))
        let direct = try RecordingDestination(root: f.local, name: "다른 회의", protectedRoot: nil)
        #expect(!direct.protected)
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
