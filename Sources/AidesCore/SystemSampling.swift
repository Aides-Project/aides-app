import Darwin
import Foundation

/// Only aggregate counters leave a selected Mac. No identifiers, paths,
/// command lines or per-process information are part of the wire format.
package struct SystemSample: Codable, Equatable, Sendable {
    package enum Pressure: String, Codable, Sendable { case normal, warning, critical, unavailable }
    package enum CPU: String, Codable, Sendable { case collecting, ready, unavailable }
    package let timestamp: Date
    package let cpuStatus: CPU
    package let cpuPercent: Int?
    package let windowMs: Int?
    package let memoryUsedBytes: Int?
    package let memoryTotalBytes: Int?
    package let pressure: Pressure
    package let volumeUsedBytes: Int?
    package let volumeAvailableBytes: Int?

    package func valid(at now: Date) -> Bool {
        let age = now.timeIntervalSince(timestamp)
        guard (-2...15).contains(age) else { return false }
        if cpuStatus == .ready {
            guard let cpuPercent, (0...100).contains(cpuPercent),
                  let windowMs, (1000...30000).contains(windowMs) else { return false }
        } else if cpuPercent != nil || windowMs != nil { return false }
        if let used = memoryUsedBytes {
            guard let total = memoryTotalBytes, used >= 0, total > 0, used <= total else { return false }
        }
        if (volumeUsedBytes == nil) != (volumeAvailableBytes == nil) { return false }
        return [memoryTotalBytes, volumeUsedBytes, volumeAvailableBytes].compactMap { $0 }
            .allSatisfy { (0...9_007_199_254_740_991).contains($0) }
    }
}

struct SystemTicks: Sendable {
    let user, system, idle, nice: UInt32
    let uptime: UInt64
    let wall: Date

    func usage(since old: SystemTicks?) -> (percent:Int, ms:Int)? {
        guard let old, uptime > old.uptime else { return nil }
        let interval = Double(uptime - old.uptime) / 1e9
        guard (1...30).contains(interval), abs(wall.timeIntervalSince(old.wall) - interval) < 0.25,
              user >= old.user, system >= old.system, idle >= old.idle, nice >= old.nice else { return nil }
        let busy = UInt64(user - old.user) + UInt64(system - old.system) + UInt64(nice - old.nice)
        let total = busy + UInt64(idle - old.idle)
        guard total > 0 else { return nil }
        return (Int((100 * busy + total / 2) / total), Int((interval * 1000).rounded()))
    }
}

/// A pull-only sampler. No timer, process enumeration or filesystem traversal.
/// One read per second at most, shared by concurrent subscribers for the grant.
package actor SystemSampler {
    private var ticks: SystemTicks?
    private var cached: (UUID, SystemSample, UInt64)?
    package init() {}

    package func read(grant: UUID) -> SystemSample {
        let now = Date()
        let uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if let (prior, sample, time) = cached, prior == grant, uptime >= time,
           uptime - time < 1_000_000_000, (0..<1).contains(now.timeIntervalSince(sample.timestamp)) {
            return sample
        }
        if cached?.0 != grant { ticks = nil }
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let cpu = Self.cpu(host, uptime:uptime, now:now)
        let delta = cpu?.usage(since:ticks)
        ticks = cpu
        let memory = Int(ProcessInfo.processInfo.physicalMemory)
        let used = Self.memory(host)
        let volume = Self.volume()
        let result = SystemSample(timestamp:now,
            cpuStatus:cpu == nil ? .unavailable : (delta == nil ? .collecting : .ready),
            cpuPercent:delta?.percent, windowMs:delta?.ms,
            memoryUsedBytes:used.flatMap { $0 <= memory ? $0 : nil }, memoryTotalBytes:memory,
            pressure:Self.pressure(), volumeUsedBytes:volume?.used, volumeAvailableBytes:volume?.available)
        cached = (grant, result, uptime)
        return result
    }

    private static func cpu(_ host:host_t, uptime:UInt64, now:Date) -> SystemTicks? {
        var stats = host_cpu_load_info_data_t()
        let size = MemoryLayout.size(ofValue:stats) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(size)
        let status = withUnsafeMutablePointer(to:&stats) { p in
            p.withMemoryRebound(to:integer_t.self, capacity:size) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard status == KERN_SUCCESS, count == size else { return nil }
        let (user, system, idle, nice) = stats.cpu_ticks
        return SystemTicks(user:user, system:system, idle:idle, nice:nice, uptime:uptime, wall:now)
    }

    private static func memory(_ host:host_t) -> Int? {
        var stats = vm_statistics64_data_t()
        let size = MemoryLayout.size(ofValue:stats) / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(size)
        let status = withUnsafeMutablePointer(to:&stats) { p in
            p.withMemoryRebound(to:integer_t.self, capacity:size) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS, count == size, stats.internal_page_count >= stats.purgeable_count else { return nil }
        // Anonymous non-purgeable pages plus wired and compressed physical pages.
        // File cache and the original uncompressed size do not count as used RAM.
        let pages = Int(stats.internal_page_count - stats.purgeable_count)
            + Int(stats.wire_count) + Int(stats.compressor_page_count)
        return pages * Int(getpagesize())
    }

    private static func pressure() -> SystemSample.Pressure {
        var level: Int32 = 0
        var count = MemoryLayout.size(ofValue:level)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &count, nil, 0) == 0,
              count == MemoryLayout.size(ofValue:level) else { return .unavailable }
        switch level {
        case 1: return .normal
        case 2: return .warning
        case 4: return .critical
        default: return .unavailable
        }
    }

    private static func volume() -> (used:Int, available:Int)? {
        // APFS volumes share free space. Subtracting free from container
        // capacity would wrongly include unrelated volumes. Read only the two
        // aggregate attributes (packed length, available bytes, used bytes).
        var fields = attrlist()
        fields.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        fields.volattr = ATTR_VOL_INFO | attrgroup_t(ATTR_VOL_SPACEUSED | ATTR_VOL_SPACEAVAIL)
        var packed = [UInt8](repeating:0, count:20)
        guard getattrlist("/System/Volumes/Data", &fields, &packed, 20, 0) == 0 else { return nil }
        return packed.withUnsafeBytes { bytes in
            guard bytes.loadUnaligned(as:UInt32.self) == 20 else { return nil }
            let available = bytes.loadUnaligned(fromByteOffset:4, as:Int64.self)
            let used = bytes.loadUnaligned(fromByteOffset:12, as:Int64.self)
            guard used >= 0, available >= 0 else { return nil }
            return (Int(used), Int(available))
        }
    }
}

/// Sent only on authenticated device poll replies. One sample can answer
/// simultaneous readers. No jobs are added to the shared device board.
package struct SystemProbe: Codable, Equatable, Sendable {
    package let grant: UUID
    package let tickets: [UUID]
    package init(grant: UUID, tickets: [UUID]) {
        self.grant = grant
        self.tickets = tickets
    }
}

package struct SystemDelivery: Codable, Sendable {
    package let probe: SystemProbe
    package let sample: SystemSample
    package init(probe: SystemProbe, sample: SystemSample) {
        self.probe = probe
        self.sample = sample
    }
}
