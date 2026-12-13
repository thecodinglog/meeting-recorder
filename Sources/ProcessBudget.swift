import Foundation
import Darwin

/// 실행 중인 자식 프로세스만 확인한다. 대기 중에는 타이머가 없다.
struct ProcessBudget {
    static let memoryLimit = min(ProcessInfo.processInfo.physicalMemory / 4, 3 * 1_024 * 1_024 * 1_024)
    static let workerThreads = 1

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
    private static let window: UInt64 = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return 5_000_000_000 * UInt64(timebase.denom) / UInt64(timebase.numer)
    }()

    mutating func check(_ process: Process) throws {
        guard let sample = ResourceSample.read(process.processIdentifier) else {
            if errno == ESRCH || !process.isRunning { return }
            throw RecordingError.invalid("작업의 자원 사용량을 확인할 수 없어 중단했습니다.")
        }
        ResourceUsageTracker.current?.observe(sample.memory)
        try check(memory: sample.memory, cpu: sample.cpu, now: sample.time)
    }

    mutating func check(memory: UInt64, cpu: UInt64, now: UInt64) throws {
        guard memory <= Self.memoryLimit else {
            throw RecordingError.invalid("메모리 한도(\(Self.memoryLimit / 1_048_576) MiB)를 넘어 작업을 중단했습니다.")
        }
        guard now >= windowStart, cpu >= previousCPU else { return }
        let elapsed = now - windowStart
        guard elapsed >= Self.window else { return }
        // 한 코어를 100%로 두고 5초 평균이 150%를 넘으면 중단한다.
        guard Double(cpu - previousCPU) <= Double(elapsed) * 1.5 else {
            throw RecordingError.invalid("CPU 사용량이 5초 평균 150%를 넘어 작업을 중단했습니다.")
        }
        windowStart = now
        previousCPU = cpu
    }
}
