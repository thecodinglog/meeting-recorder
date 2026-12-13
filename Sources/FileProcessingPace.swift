import Darwin
import Foundation

/// 파일 처리 전용 큐에서만 사용한다. 녹음 콜백에서는 호출하지 않는다.
struct FileProcessingPace {
    enum Work {
        case file, mix

        func cpuTime() -> UInt64 {
            clock_gettime_nsec_np(self == .mix ? CLOCK_PROCESS_CPUTIME_ID : CLOCK_THREAD_CPUTIME_ID)
        }
    }

    private let work: Work
    private var start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    private var cpuStart: UInt64

    init(_ work: Work = .file) {
        self.work = work
        cpuStart = work.cpuTime()
    }

    static func delay(elapsed: UInt64, cpu: UInt64, work: Work = .file) -> UInt64 {
        // 합본은 AVFoundation의 인코더 스레드를 포함해 한 코어를 목표로 한다.
        if work == .mix {
            return cpu > elapsed ? min(20_000_000, cpu - elapsed) : 0
        }
        // ZIP 복원과 체크섬 계산은 작업 스레드 한 코어의 절반을 목표로 한다.
        guard cpu > elapsed / 2 else { return 0 }
        return min(20_000_000, 2 * min(cpu, elapsed) - elapsed)
    }

    mutating func checkpoint() throws {
        try Task.checkCancellation()
        waitIfNeeded()
        try Task.checkCancellation()
    }

    mutating func waitIfNeeded() {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard now >= start, now - start >= 20_000_000 else { return }
        let cpu = work.cpuTime()
        if cpu > cpuStart {
            let delay = Self.delay(elapsed: now - start, cpu: cpu - cpuStart, work: work)
            if delay > 0 {
                Thread.sleep(forTimeInterval: Double(delay) / 1_000_000_000)
            }
        }
        start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        // 합본 큐가 쉬는 동안 인코더가 쓴 CPU 시간은 다음 구간에 합산한다.
        cpuStart = work == .mix ? cpu : work.cpuTime()
    }
}
