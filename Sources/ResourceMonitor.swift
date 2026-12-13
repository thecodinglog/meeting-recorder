import Foundation
import Darwin
import IOKit.ps
import notify

/// 전원 공급원이 바뀌거나 macOS가 메모리 압박을 알릴 때만 작업 큐를 갱신한다.
@MainActor
final class ResourceMonitor {
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: .main)
    private var powerToken: Int32 = -1
    private(set) var underPressure = false
    private(set) var onBattery = false
    var onChange: (() -> Void)?

    init() {
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            let event = self.pressure.data
            let limited = event.contains(.critical) || event.contains(.warning)
            guard self.underPressure != limited else { return }
            self.underPressure = limited
            self.onChange?()
        }
        pressure.activate()
        notify_register_dispatch(kIOPSNotifyPowerSource, &powerToken, .main) { [weak self] _ in
            Task { @MainActor in self?.refreshPower() }
        }
        refreshPower()
    }

    deinit {
        pressure.cancel()
        if powerToken >= 0 { notify_cancel(powerToken) }
    }

    private func refreshPower() {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return }
        let battery = (source as String) == kIOPMBatteryPowerKey
        guard battery != onBattery else { return }
        onBattery = battery
        onChange?()
    }

    /// 앱 시작 전에 이미 메모리가 부족한 경우를 보완한다. 비활성 페이지도 회수할 수 있는
    /// 여유분에 포함하고, 조회할 수 없으면 macOS의 메모리 압박 이벤트만 사용한다.
    nonisolated static func limitedStartupMemory() -> Bool {
        var info = vm_statistics64_data_t()
        let capacity = MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return false }
        let pages = UInt64(info.free_count) + UInt64(info.inactive_count)
        return pages * UInt64(getpagesize()) < 512 * 1_024 * 1_024
    }
}

/// 한 작업이 실행한 프로그램과 그 하위 프로세스의 합산 메모리 최댓값을 보관한다.
final class ResourceUsageTracker: @unchecked Sendable {
    @TaskLocal static var current: ResourceUsageTracker?
    private let lock = NSLock()
    private var maximum: UInt64 = 0
    var peakBytes: UInt64 { lock.withLock { maximum } }

    func observe(_ bytes: UInt64) {
        lock.withLock { maximum = max(maximum, bytes) }
    }
}

struct ResourceSample {
    let time: UInt64
    let cpu: UInt64
    let memory: UInt64
    var started: UInt64 = 0

    static func read(_ pid: pid_t = getpid()) -> Self? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return nil }
        return Self(time: mach_absolute_time(), cpu: usage.ri_user_time + usage.ri_system_time,
                    memory: max(usage.ri_phys_footprint, usage.ri_resident_size), started: usage.ri_proc_start_abstime)
    }

    func percentage(since prior: Self) -> Double {
        guard time > prior.time, cpu >= prior.cpu else { return 0 }
        return Double(cpu - prior.cpu) * 100 / Double(time - prior.time)
    }
}
