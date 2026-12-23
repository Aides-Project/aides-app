import Foundation
import Testing
@testable import AidesCore

struct SystemSamplingTests {
    @Test func countersRequireSoundElapsedTimeAndEveryMonotonicState() {
        let time = Date()
        func ticks(_ user:UInt32, _ idle:UInt32, _ seconds:UInt64, sleep:Double = 0) -> SystemTicks {
            SystemTicks(user:user, system:1, idle:idle, nice:0, uptime:seconds*1_000_000_000,
                        wall:time.addingTimeInterval(Double(seconds)+sleep))
        }
        let first = ticks(1,1,1)
        #expect(first.usage(since:nil) == nil)
        #expect(ticks(2,2,1).usage(since:first) == nil)
        #expect(ticks(1,1,2).usage(since:first) == nil)
        #expect(ticks(0,50,2).usage(since:first) == nil)
        #expect(ticks(5,10,32).usage(since:first) == nil)
        let wake = ticks(9,5,2,sleep:15)
        #expect(wake.usage(since:first) == nil)
        let delta = ticks(10,8,7,sleep:15).usage(since:wake)
        #expect(delta?.percent == 25)
        #expect(delta?.ms == 5000)
    }

    @Test func actualAggregateReadThrottlesAndDoesNotCrossGrants() async throws {
        let sampler = SystemSampler()
        let grant = UUID()
        let first = await sampler.read(grant:grant)
        #expect(first.valid(at:.now))
        #expect(first.cpuStatus == .collecting)
        #expect(first.memoryTotalBytes == Int(ProcessInfo.processInfo.physicalMemory))
        #expect(first.memoryUsedBytes != nil)
        #expect(first.volumeUsedBytes != nil && first.volumeAvailableBytes != nil)
        #expect(await sampler.read(grant:grant) == first)
        try await Task.sleep(for:.milliseconds(1150))
        let next = await sampler.read(grant:grant)
        #expect(next.valid(at:.now))
        #expect(next.cpuStatus == .ready)
        #expect(await sampler.read(grant:UUID()).cpuStatus == .collecting)
        #expect(!next.valid(at:.now.addingTimeInterval(16)))
        #expect(!next.valid(at:.now.addingTimeInterval(-5)))
    }
}
