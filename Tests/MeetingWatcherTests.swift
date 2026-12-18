import Foundation
import Testing
@testable import MeetingRecorder

@MainActor
private final class FakeMicActivity: MicActivityMonitoring {
    var onChange: (() -> Void)?
    var isListening = false
    var registrationFails = false
    var listenFails = false
    var requiresPolling: Bool { registrationFails || !isListening }
    var isAnyInputRunning = false
    var starts = 0

    func start() { starts += 1; isListening = !listenFails }
    func stop() { isListening = false }
    func change(running: Bool) {
        isAnyInputRunning = running
        onChange?()
    }
}

@MainActor
private final class FakeMicUsage: MicUsageQuerying {
    var users: [String] = []
    var queries = 0
    func inputBundleIDs(matching prefixes: [String]) -> [String] {
        queries += 1
        return users.filter { id in prefixes.contains { id.hasPrefix($0) } }
    }
}

@MainActor
private final class DetectionFixture {
    let defaults = UserDefaults(suiteName: "MeetingWatcherTests.\(UUID().uuidString)")!
    let activity = FakeMicActivity()
    let usage = FakeMicUsage()
    let watcher: MeetingWatcher
    var clock: TimeInterval = 1_000
    private var settings = MeetingWatcher.defaults

    init() {
        // 일반 회의 감지만 검증한다. 전화 자동 녹음은 별도 테스트에서 다룬다.
        settings[MeetingWatcher.phoneAutoRecordKey] = false
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        var now: (() -> TimeInterval)?
        watcher = MeetingWatcher(defaults: defaults, micActivity: activity, micUsage: usage, now: { now?() ?? 0 })
        now = { [unowned self] in self.clock }
    }

    func configure(_ values: [String: Any]) {
        settings.merge(values) { _, new in new }
        defaults.setVolatileDomain(settings, forName: UserDefaults.argumentDomain)
        watcher.updateDetection()
    }

    func stop() { configure([MeetingWatcher.enabledKey: false]) }
}

@Suite(.serialized)
@MainActor
struct MeetingWatcherTests {
    @Test func idleDoesNotPollOrQueryProcesses() async throws {
        let f = DetectionFixture()
        defer { f.stop() }
        f.watcher.updateDetection()
        #expect(f.activity.isListening)
        #expect(!f.watcher.isPolling)
        // 기존 폴링 주기보다 길게 기다려 예약된 조회도 없는지 확인한다.
        try await Task.sleep(for: .seconds(2.7))
        #expect(f.usage.queries == 0)
    }

    @Test func noSelectedAppsStopsAllAudioMonitoring() {
        let f = DetectionFixture()
        defer { f.stop() }
        f.activity.isAnyInputRunning = true
        f.configure(Dictionary(uniqueKeysWithValues: MeetingWatcher.apps.map { ($0.key, false as Any) }))
        #expect(!f.activity.isListening)
        #expect(!f.watcher.isPolling)
        #expect(f.activity.starts == 0)
        #expect(f.usage.queries == 0)
    }

    @Test func meetingStartAndEndKeepDebounceThenReturnToIdle() {
        let f = DetectionFixture()
        defer { f.stop() }
        f.watcher.updateDetection()
        f.usage.users = ["com.microsoft.teams.helper"]
        f.activity.change(running: true)
        #expect(f.watcher.isPolling)
        #expect(f.usage.queries == 1)
        #expect(f.watcher.activeApp == nil)
        f.watcher.poll()
        #expect(f.watcher.activeApp == "Microsoft Teams")

        f.usage.users = []
        f.activity.change(running: false)
        for _ in 0..<4 { f.watcher.poll() }
        #expect(f.watcher.activeApp == "Microsoft Teams")
        #expect(f.watcher.isPolling)
        f.watcher.poll()
        #expect(f.watcher.activeApp == nil)
        #expect(!f.watcher.isPolling)
    }

    @Test func briefMicUseDoesNotLeavePollingRunning() {
        let f = DetectionFixture()
        defer { f.stop() }
        f.watcher.updateDetection()
        f.usage.users = ["us.zoom.xos"]
        f.activity.change(running: true)
        f.usage.users = []
        f.activity.change(running: false)
        f.watcher.poll()
        #expect(f.watcher.activeApp == nil)
        #expect(!f.watcher.isPolling)
    }

    @Test func listenerFailureFallsBackToPolling() {
        let f = DetectionFixture()
        defer { f.stop() }
        f.activity.registrationFails = true
        f.watcher.updateDetection()
        #expect(f.watcher.isPolling)
        f.usage.users = ["us.zoom.xos"]
        f.watcher.poll()
        f.watcher.poll()
        #expect(f.watcher.activeApp == "Zoom")
    }

    @Test func disabledDetectionIgnoresLateAudioEvents() {
        let f = DetectionFixture()
        f.watcher.updateDetection()
        f.stop()
        f.activity.change(running: true)
        #expect(!f.activity.isListening)
        #expect(!f.watcher.isPolling)
        #expect(f.usage.queries == 0)
    }

    @Test func extraPrefixesRemainDetectableWithBuiltInAppsOff() {
        let f = DetectionFixture()
        defer { f.stop() }
        f.configure(Dictionary(uniqueKeysWithValues: MeetingWatcher.apps.map { ($0.key, false as Any) }))
        f.configure(["detectExtraPrefixes": ["example.meeting"]])
        #expect(f.activity.isListening)
        f.usage.users = ["example.meeting.helper"]
        f.activity.change(running: true)
        f.watcher.poll()
        #expect(f.watcher.activeApp == "테스트 앱")
    }

    @Test func deviceRunningWithoutMeetingAppPollsSlowlyAfterGrace() {
        let f = DetectionFixture()
        defer { f.stop() }
        f.watcher.updateDetection()
        // 입출력 겸용 헤드셋으로 재생만 하는 경우: 장치는 켜졌지만 회의 앱 입력은 없다.
        f.activity.change(running: true)
        #expect(f.usage.queries == 1)
        #expect(f.watcher.pollInterval == MeetingWatcher.fastPollSeconds)
        f.clock += MeetingWatcher.fastGraceSeconds + 0.1
        f.watcher.poll()
        #expect(f.watcher.pollInterval == MeetingWatcher.slowPollSeconds)

        // 회의 앱이 보이면 바로 빠른 주기로 돌아가 두 번 확인한다.
        f.usage.users = ["us.zoom.xos"]
        f.watcher.poll()
        #expect(f.watcher.pollInterval == MeetingWatcher.fastPollSeconds)
        f.watcher.poll()
        #expect(f.watcher.activeApp == "Zoom")
    }

    @Test func audioChangeWhileSlowChecksImmediatelyWithThrottle() {
        let f = DetectionFixture()
        defer { f.stop() }
        f.watcher.updateDetection()
        f.activity.change(running: true)
        f.clock += MeetingWatcher.fastGraceSeconds + 0.1
        f.watcher.poll()
        #expect(f.watcher.pollInterval == MeetingWatcher.slowPollSeconds)
        let queries = f.usage.queries
        // 프로세스 목록 변경 등으로 다시 알림이 오면 느린 주기를 기다리지 않는다.
        f.clock += 2
        f.activity.change(running: true)
        #expect(f.usage.queries == queries + 1)
        #expect(f.watcher.pollInterval == MeetingWatcher.fastPollSeconds)
    }

    @Test func partialListenerFailurePollsSlowlyButTotalFailureStaysFast() {
        let partial = DetectionFixture()
        defer { partial.stop() }
        partial.activity.registrationFails = true
        partial.watcher.updateDetection()
        #expect(partial.watcher.pollInterval == MeetingWatcher.slowPollSeconds)

        let total = DetectionFixture()
        defer { total.stop() }
        total.activity.listenFails = true
        total.watcher.updateDetection()
        #expect(total.watcher.pollInterval == MeetingWatcher.fastPollSeconds)
    }

    @Test func recordingStartedBeforeMeetingIsRemembered() {
        let f = DetectionFixture()
        defer { f.stop() }
        let recorder = WatcherRecorder()
        recorder.isRecording = true
        f.watcher.attach(recorder)
        f.usage.users = ["us.zoom.xos"]
        f.activity.change(running: true)
        f.watcher.poll()
        #expect(f.watcher.activeApp == "Zoom")
        #expect(f.watcher.recordingPredatesMeeting)
        // 회의 중 정지 후 다시 시작한 녹음은 회의와 함께 끝나도 된다.
        f.watcher.recordingStopped()
        #expect(!f.watcher.recordingPredatesMeeting)
    }

    @Test func sharedCallServicesAreRecognized() {
        #expect(MicUsage.isSharedCallService("com.apple.avconferenced"))
        #expect(MicUsage.isSharedCallService("com.apple.telephonyutilities.callservicesd.helper"))
        #expect(!MicUsage.isSharedCallService("com.apple.avconferencedX"))
        #expect(!MicUsage.isSharedCallService("us.zoom.xos"))
    }
}

@MainActor
private final class WatcherRecorder: MeetingRecordingControl {
    var isRecording = false
    var isStarting = false
    var isSaving = false
    func start() { isRecording = true }
    func stop() { isRecording = false }
}
