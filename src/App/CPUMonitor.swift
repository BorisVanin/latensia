import Darwin
import Foundation

/// Shares of CPU time in the last second. Host: 1 is all cores. Threads: 1 is one core.
nonisolated struct CPULoad: Sendable {
    var host: Double?
    var generator: Double?
    var display: Double?
}

/// Calculates the CPU load from the times the system counts for the Mac and for each thread.
nonisolated struct CPUMonitor {
    private let hostPort = mach_host_self()
    private var lastTime = 0.0
    private var lastTicks: (busy: UInt32, idle: UInt32)?
    private var lastThreads: (engine: ObjectIdentifier, generator: Double, display: Double)?

    /// A new value once per second, nil in between.
    mutating func sample(engine: FrameEngine?) -> CPULoad? {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastTime
        guard elapsed >= 0.95 else { return nil }
        lastTime = now
        var load = CPULoad()

        let ticks = hostTicks()
        if let ticks, let last = lastTicks {
            let busy = Double(ticks.busy &- last.busy)
            let total = busy + Double(ticks.idle &- last.idle)
            if total > 0 { load.host = busy / total }
        }
        lastTicks = ticks

        guard let engine, let times = engine.threadTimes() else {
            lastThreads = nil
            return load
        }
        if let last = lastThreads, last.engine == ObjectIdentifier(engine) {
            load.generator = max(0, times.generator - last.generator) / elapsed
            load.display = max(0, times.display - last.display) / elapsed
        }
        lastThreads = (ObjectIdentifier(engine), times.generator, times.display)
        return load
    }

    /// CPU seconds a thread has used since it started, or nil if it has ended.
    static func time(of thread: thread_t) -> Double? {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.user_time.seconds + info.system_time.seconds)
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000_000
    }

    private func hostTicks() -> (busy: UInt32, idle: UInt32)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let (user, system, idle, nice) = info.cpu_ticks
        return (user &+ system &+ nice, idle)
    }
}
