import Foundation

/// 녹음 중에만 활동을 유지하고, 설정 변경·정지 시 기존 활동을 해제한다.
final class RecordingActivity {
    private let begin: (ProcessInfo.ActivityOptions) -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    private var token: NSObjectProtocol?
    private var options: ProcessInfo.ActivityOptions?

    var isActive: Bool { token != nil }

    init(
        begin: @escaping (ProcessInfo.ActivityOptions) -> NSObjectProtocol = {
            ProcessInfo.processInfo.beginActivity(options: $0, reason: "회의 녹음 중")
        },
        end: @escaping (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }
    ) {
        self.begin = begin
        self.end = end
    }

    /// 녹음을 이어 가는 데는 시스템 잠자기 방지만 있으면 된다.
    /// 화면은 `keepDisplayOn`일 때만 켜 둔다. 화면이 노트북 배터리를 가장 많이 쓰기 때문이다.
    func update(isRecording: Bool, preventSleep: Bool, keepDisplayOn: Bool = true) {
        let next: ProcessInfo.ActivityOptions? = isRecording
            ? (preventSleep
                ? (keepDisplayOn ? [.userInitiated, .idleDisplaySleepDisabled] : .userInitiated)
                : .userInitiatedAllowingIdleSystemSleep)
            : nil
        guard next != options else { return }
        // 설정 변경 중에도 녹음 활동이 끊기지 않도록 새 활동을 먼저 시작한다.
        let previous = token
        token = next.map(begin)
        options = next
        if let previous { end(previous) }
    }

    deinit {
        if let token { end(token) }
    }
}
