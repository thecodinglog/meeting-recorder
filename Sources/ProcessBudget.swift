import Foundation
import Darwin

/// 개별 작업과 앱 전체의 한도를 함께 검사한다.
final class ProcessBudget {
    static let memoryLimit = min(ProcessInfo.processInfo.physicalMemory / 4, 3 * 1_024 * 1_024 * 1_024)
    static let workerThreads = 1
    /// 강제 종료한 뒤 종료를 확인하는 최대 시간(초).
    private static let exitLimit: TimeInterval = 3

    static func environment(_ base: [String: String]) -> [String: String] {
        var result = base
        for key in ["OMP_NUM_THREADS", "OPENBLAS_NUM_THREADS", "MKL_NUM_THREADS",
                    "VECLIB_MAXIMUM_THREADS", "NUMEXPR_NUM_THREADS", "RAYON_NUM_THREADS"] {
            result[key] = String(workerThreads)
        }
        result["OMP_WAIT_POLICY"] = "PASSIVE"
        return result
    }

    private var windowStart = mach_absolute_time()
    private var previousCPU: UInt64 = 0
    static let cpuLimit = 1.5
    static let window: UInt64 = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return 5_000_000_000 * UInt64(timebase.denom) / UInt64(timebase.numer)
    }()

    private var registered: pid_t?
    deinit { if let registered { RunningCommands.shared.remove(registered) } }

    func check(_ process: Process) throws {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        if registered == nil { registered = pid }
        let observation = try RunningCommands.shared.check(pid)
        guard let sample = observation.sample else { return }
        ResourceUsageTracker.current?.observe(observation.memory)
        try check(memory: sample.memory, cpu: sample.cpu, now: sample.time)
    }

    /// 앱이 실행한 전용 프로세스 그룹만 함께 종료한다. 공유 그룹이면 직접 실행한 작업만 종료한다.
    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 1, pid != getpid() else { return }
        let isolated = getpgid(pid) == pid && pid != getpgrp()
        if isolated { kill(-pid, SIGTERM) }
        else { process.terminate() }
        Thread.sleep(forTimeInterval: 0.2)
        if process.isRunning {
            if isolated, getpgid(pid) == pid { kill(-pid, SIGKILL) }
            else { kill(pid, SIGKILL) }
        }
        // waitUntilExit()는 종료 알림을 놓치면 끝없이 멈출 수 있어, 런루프와 무관한 상태만 제한 시간 동안 확인한다.
        let deadline = DispatchTime.now() + exitLimit
        while process.isRunning, DispatchTime.now() < deadline { Thread.sleep(forTimeInterval: 0.01) }
    }

    func check(memory: UInt64, cpu: UInt64, now: UInt64) throws {
        guard memory <= Self.memoryLimit else {
            throw RecordingError.invalid("메모리 한도(\(Self.memoryLimit / 1_048_576) MiB)를 넘어 작업을 중단했습니다.")
        }
        guard now >= windowStart, cpu >= previousCPU else { return }
        let elapsed = now - windowStart
        guard elapsed >= Self.window else { return }
        // 한 코어를 100%로 두고 5초 평균이 150%를 넘으면 중단한다.
        guard Double(cpu - previousCPU) <= Double(elapsed) * Self.cpuLimit else {
            throw RecordingError.invalid("CPU 사용량이 5초 평균 150%를 넘어 작업을 중단했습니다.")
        }
        windowStart = now
        previousCPU = cpu
    }
}
