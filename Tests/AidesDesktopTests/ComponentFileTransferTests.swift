import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

private actor ComponentTransferBuffer {
    var data = Data()
    var progress = [Int]()
    func append(_ bytes: Data) { data.append(bytes) }
    func report(_ size: Int) { progress.append(size) }
}

struct ComponentFileTransferTests {
    @Test func clientChecksLengthDigestAndCancellation() async throws {
        let data = Data((0..<900001).map { UInt8(truncatingIfNeeded: $0) })
        let meta = ComponentJSON.object(["transfer":.string(String(repeating: "a", count: 64)),
            "size":.number(Double(data.count)), "digest":.string(LocalImport.digest(data))])
        let output = ComponentTransferBuffer()
        try await ServerClient.receiveComponentFile(meta, limit: data.count, fetch: { payload, count in
            let start = try #require(payload["offset"]?.intValue)
            #expect(payload["count"]?.intValue == count)
            return data.subdata(in: start..<(start + count))
        }, consume: { await output.append($0) }, progress: { done, total in
            #expect(total == data.count)
            await output.report(done)
        })
        #expect(await output.data == data)
        #expect(await output.progress == [262144,524288,786432,900001])
        for n in [0,1,2] {
            await #expect(throws: ServerError.self) {
                try await ServerClient.receiveComponentFile(meta, limit: n == 0 ? 20 : data.count,
                    fetch: { _, count in Data(repeating: 1, count: n == 1 ? count - 1 : count) },
                    consume: { _ in }, progress: { _,_ in })
            }
        }
        let task = Task {
            try await ServerClient.receiveComponentFile(meta, limit: data.count, fetch: { _,count in
                withUnsafeCurrentTask { $0?.cancel() }
                return data.prefix(count)
            }, consume: { _ in Issue.record() }, progress: { _,_ in Issue.record() })
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
