import Foundation
import Testing
@testable import MeetingRecorder

struct RecordingAlertTests {
    @Test func mutedMicAndRecoveredSignalDoNotRepeatNotifications() {
        var state = RecordingAlertState(now: 0)
        #expect(state.observe(now: 29, system: 0, microphone: 0, micEnabled: true).isEmpty)
        #expect(state.observe(now: 59, system: 0, microphone: 0, micEnabled: false).isEmpty)
        #expect(state.observe(now: 60, system: 0, microphone: 0, micEnabled: false) == [.system])
        state.resetMicrophone(now: 82)
        #expect(state.observe(now: 111, system: 1, microphone: 0, micEnabled: true).isEmpty)
        #expect(!state.active.contains(.system))
        #expect(state.observe(now: 112, system: 1, microphone: 0, micEnabled: true) == [.microphone])
        #expect(state.observe(now: 113, system: 1, microphone: 1, micEnabled: true).isEmpty)
        #expect(state.active.isEmpty)
        #expect(state.observe(now: 190, system: 0, microphone: 0, micEnabled: true).isEmpty)
        #expect(state.active == [.microphone, .system])
    }

    @Test func diskEstimateReservesSpaceAndChangesWithChannelCount() {
        let bytes: Int64 = 256 * 1_024 * 1_024 + 140_000 * 60 * 30
        #expect(RecordingAlertState.remainingMinutes(bytes: bytes, withMicrophone: true) == 30)
        #expect(RecordingAlertState.remainingMinutes(bytes: bytes, withMicrophone: false) > 30)
        #expect(RecordingAlertState.remainingMinutes(bytes: 1024, withMicrophone: true) == 0)
        var state = RecordingAlertState(now: 0)
        let alerts = [state.updateDisk(minutes: 30), state.updateDisk(minutes: 29),
                      state.updateDisk(minutes: nil), state.updateDisk(minutes: 60)]
        #expect(alerts == [false, true, false, false])
        #expect(!state.active.contains(.disk))
        let changes = [state.mark(.inputChanged), state.mark(.inputChanged), state.mark(.outputChanged)]
        #expect(changes == [true, false, true])
    }

    @Test func cpuReadingUsesOneCoreAsOneHundredPercent() {
        let before = ResourceSample(time: 80, cpu: 110, memory: 42)
        let after = ResourceSample(time: 100, cpu: 120, memory: 56)
        #expect(after.percentage(since: before) == 50)
        #expect(before.percentage(since: after) == 0)
    }
}

@MainActor
struct ResourcePolicyTests {
    private func request(_ name: String, automatic: Bool = false) -> TranscriptionQueue.Request {
        .init(source: URL(fileURLWithPath: "/tmp/queue-power/\(name)"), automatic: automatic)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func batteryDefersAutomaticJobsUntilOverrideOrPowerConnection() async throws {
        let queue = TranscriptionQueue { $0.source }
        queue.setResourceHolds(recording: false, battery: true, memory: false)
        queue.enqueue([request("manual"), request("automatic1", automatic: true), request("automatic2", automatic: true)])
        try await waitUntil { queue.hold == .battery }
        #expect(queue.completedCount == 1)
        #expect(queue.waitingCount == 2)
        #expect(queue.waitingReason != nil)
        queue.startOnBattery()
        try await waitUntil { queue.hold == .battery && queue.completedCount == 2 }
        queue.setResourceHolds(recording: false, battery: false, memory: false)
        try await waitUntil { queue.completedCount == 3 }
        #expect(queue.waitingReason == nil)
    }

    @Test func changingHoldConditionsNeverBypassesMemoryPressure() async throws {
        let queue = TranscriptionQueue { $0.source }
        queue.setResourceHolds(recording: true, battery: true, memory: false)
        queue.enqueue([request("new", automatic: true)])
        #expect(queue.hold == .recording)
        queue.setSavingRecording(true)
        queue.setResourceHolds(recording: false, battery: false, memory: true)
        #expect(queue.hold == .saving)
        queue.setSavingRecording(false)
        queue.startOnBattery()
        #expect(queue.hold == .memory)
        #expect(!queue.isProcessing)
        queue.setResourceHolds(recording: false, battery: false, memory: false)
        try await waitUntil { queue.completedCount == 1 }
    }

    @Test func activeJobFinishesAndWaitingJobsCanBeClearedForQuit() async throws {
        var release: CheckedContinuation<Void, Never>?
        let queue = TranscriptionQueue { request in
            await withCheckedContinuation { release = $0 }
            ResourceUsageTracker.current?.observe(1234)
            ResourceUsageTracker.current?.observe(512)
            return request.source
        }
        var drains = 0
        queue.onDrain = { drains += 1 }
        queue.enqueue([request("working"), request("waiting")])
        try await waitUntil { release != nil }
        queue.setResourceHolds(recording: false, battery: false, memory: true)
        release?.resume()
        try await waitUntil { queue.hold == .memory }
        #expect(queue.items.first?.peakBytes == 1234)
        #expect(queue.items.first?.elapsed != nil)
        #expect(queue.completedCount == 1)
        #expect(drains == 0)
        queue.removeAllWaiting()
        #expect(queue.waitingReason == nil)
        #expect(queue.pendingCount == 0)
        #expect(drains == 1)
    }

    @Test func removalClearsOldOutputWithoutRemovingPendingWork() async throws {
        let oldFolder = request("archive").source
        let queue = TranscriptionQueue { _ in oldFolder.appendingPathComponent("전사.txt") }
        queue.enqueue([request("external")])
        try await waitUntil { !queue.isProcessing }
        queue.setResourceHolds(recording: true, battery: false, memory: false)
        queue.enqueue([request("archive")])
        queue.clearHistory(in: oldFolder)
        #expect(queue.waitingCount == 1)
        #expect(queue.completedCount == 0)
        queue.removeAllWaiting()
    }
}
