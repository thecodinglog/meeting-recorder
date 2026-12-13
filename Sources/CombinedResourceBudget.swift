import Darwin
import Foundation

/// 앱이 직접 실행한 작업별로 하위 프로세스까지 묶는다. 실행 중인 시스템 전체를 열거하지 않는다.
struct ProcessSnapshot: Sendable {
    let app: ResourceSample
    let workers: [pid_t: [pid_t: ResourceSample]]
    var memory: UInt64 { workers.keys.reduce(app.memory) { $0 + memory(of: $1) } }

    func memory(of worker: pid_t) -> UInt64 {
        workers[worker]?.values.reduce(0) { $0 + $1.memory } ?? 0
    }

    func cpu(of worker: pid_t, since before: Self) -> UInt64 {
        guard let family = workers[worker] else { return 0 }
        return family.reduce(0) { total, pair in
            let (pid, sample) = pair
            if let prior = before.workers[worker]?[pid], prior.started == sample.started {
                return total + (sample.cpu >= prior.cpu ? sample.cpu - prior.cpu : 0)
            }
            // PID 재사용과 측정 도중 새로 시작한 프로그램을 구분한다.
            return total + (sample.started >= before.app.time ? sample.cpu : 0)
        }
    }

    func percentage(since before: Self) -> Double {
        guard app.time > before.app.time else { return 0 }
        let external = workers.keys.reduce(UInt64(0)) { $0 + cpu(of: $1, since: before) }
        return app.percentage(since: before.app) + 100 * Double(external) / Double(app.time - before.app.time)
    }

    static func read(roots: Set<pid_t>) throws -> Self {
        guard let app = ResourceSample.read() else {
            throw RecordingError.invalid("앱의 메모리와 CPU 사용량을 확인할 수 없습니다.")
        }
        var workers = [pid_t: [pid_t: ResourceSample]]()
        var visited: Set<pid_t> = [getpid()]
        let maxProcesses = 64
        var children = [pid_t](repeating: 0, count: maxProcesses + 1)
        for root in roots {
            var pending = [root]
            while let pid = pending.popLast() {
                guard pid > 1, visited.insert(pid).inserted else { continue }
                guard visited.count <= maxProcesses + 1 else {
                    throw RecordingError.invalid("한 번에 실행할 수 있는 외부 프로세스 수를 초과했습니다.")
                }
                guard let reading = ResourceSample.read(pid) else {
                    if errno == ESRCH || (kill(pid, 0) != 0 && errno == ESRCH) { continue }
                    throw RecordingError.invalid("외부 작업의 자원 사용량을 확인할 수 없어 중단했습니다.")
                }
                workers[root, default: [:]][pid] = reading
                let count = children.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
                guard count >= 0 else {
                    if errno == ESRCH { continue }
                    throw RecordingError.invalid("하위 프로세스의 자원 사용량을 확인할 수 없습니다.")
                }
                guard count <= maxProcesses else {
                    throw RecordingError.invalid("하위 프로세스가 너무 많아 작업을 중단했습니다.")
                }
                for child in children.prefix(Int(count)) where !roots.contains(child) {
                    pending.append(child)
                }
            }
        }
        return Self(app: app, workers: workers)
    }
}

struct CombinedResourceBudget {
    enum Limit: Equatable {
        case memory(pid_t), cpu(pid_t)

        var worker: pid_t {
            switch self { case .memory(let pid), .cpu(let pid): pid }
        }

        var error: RecordingError {
            switch self {
            case .memory:
                .invalid("앱과 외부 작업의 합산 메모리가 \(ProcessBudget.memoryLimit / 1_048_576) MiB를 넘어 메모리를 가장 많이 쓰는 외부 작업을 중단했습니다.")
            case .cpu:
                .invalid("앱과 외부 작업의 5초 평균 CPU 사용량이 150%를 넘어 CPU를 가장 많이 쓰는 외부 작업을 중단했습니다.")
            }
        }
    }

    private var previous: ProcessSnapshot?
    private var start: UInt64 = 0
    private var consumed: UInt64 = 0
    private var perWorker: [pid_t: UInt64] = [:]

    mutating func observe(_ current: ProcessSnapshot) -> Limit? {
        let now = current.app.time
        defer { previous = current }
        let active = current.workers.keys
        if previous == nil { start = now }
        // 메모리는 즉시 검사한다. 앱 본체와 녹음은 중단 대상으로 선택하지 않는다.
        if current.memory > ProcessBudget.memoryLimit,
           let largest = active.max(by: { current.memory(of: $0) < current.memory(of: $1) }) {
            return .memory(largest)
        }
        guard let previous, now >= previous.app.time, current.app.cpu >= previous.app.cpu,
              now - previous.app.time <= ProcessBudget.window else {
            start = now
            consumed = 0
            perWorker.removeAll(keepingCapacity: true)
            return nil
        }
        consumed += current.app.cpu - previous.app.cpu
        perWorker = perWorker.filter { current.workers[$0.key] != nil }
        for pid in active {
            let delta = current.cpu(of: pid, since: previous)
            consumed += delta
            perWorker[pid, default: 0] += delta
        }
        let elapsed = now - start
        guard elapsed >= ProcessBudget.window else { return nil }
        defer {
            start = now
            consumed = 0
            perWorker.removeAll(keepingCapacity: true)
        }
        guard Double(consumed) > Double(elapsed) * ProcessBudget.cpuLimit,
              let largest = perWorker.max(by: { $0.value < $1.value }) else { return nil }
        return .cpu(largest.key)
    }
}

/// 기존 실행 루프가 표본을 공유한다. 외부 작업이 끝나면 등록 정보와 표본을 해제한다.
final class RunningCommands: @unchecked Sendable {
    static let shared = RunningCommands()
    private let lock = NSLock()
    private var roots = Set<pid_t>()
    private var last: ProcessSnapshot?
    private var budget = CombinedResourceBudget()
    private var stopping: CombinedResourceBudget.Limit?

    func remove(_ pid: pid_t) {
        lock.withLock {
            roots.remove(pid)
            last = nil
            if stopping?.worker == pid { stopping = nil }
            if roots.isEmpty { budget = CombinedResourceBudget() }
        }
    }

    func check(_ pid: pid_t) throws -> (sample: ResourceSample?, memory: UInt64) {
        try lock.withLock {
            let inserted = roots.insert(pid).inserted
            let now = mach_absolute_time()
            if inserted || last == nil || now - (last?.app.time ?? 0) >= ProcessBudget.window / 25 {
                let current = try ProcessSnapshot.read(roots: roots)
                last = current
                if stopping == nil { stopping = budget.observe(current) }
            }
            if let stopping, stopping.worker == pid { throw stopping.error }
            return (last?.workers[pid]?[pid], last?.memory(of: pid) ?? 0)
        }
    }

    func snapshot() async -> ProcessSnapshot? {
        let roots = lock.withLock { self.roots }
        return try? ProcessSnapshot.read(roots: roots)
    }
}
