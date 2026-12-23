#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class DataFormatTestBundle {}
private let runnerFolder = Bundle(for: DataFormatTestBundle.self).bundleURL.deletingLastPathComponent()

struct DataFormatTests {
    @Test func discoveryAndLimits() async throws {
        let descriptor = FormatRegistration.data.describe(target: UUID(), directory: runnerFolder)
        #expect(descriptor["available"] == .bool(true))
        #expect(descriptor["maxFiles"] == .int(1))
        #expect(descriptor["maxInputBytes"] == .int(4 << 20))
        #expect(descriptor["operations"]?.list.map { $0["action"]?.text } == ["inspect", "transform"])
        #expect(FormatRegistration.text.describe(target: UUID(), directory: runnerFolder)["maxFiles"] == .int(16))
        let handle = CJ.string(String(repeating: "a", count: 64))
        #expect(throws: ComponentAdapterError.limit) {
            try FormatInvocation(profile: "data", action: "inspect", input: .object(["handle": handle, "attachments": .array([handle])]))
        }
        let input = CJ.object(["handle": handle])
        let inspect = try FormatInvocation(profile: "data", action: "inspect", input: input)
        await #expect(throws: ComponentAdapterError.limit) {
            try await inspect.run([Data(count: (4 << 20) + 1)], directory: runnerFolder, check: {})
        }
        #expect(throws: ComponentAdapterError.invalid) {
            try FormatInvocation(profile: "data", action: "transform", input: .object(["name": .string("a.xls")]))
        }
    }

    @Test func workerRejectsMaliciousInputWithoutPoisoningLaterJobs() async throws {
        for (source, code) in [
            ("<!DOCTYPE root [<!ENTITY ext SYSTEM 'file:///unavailable'>]><root>&ext;</root>", "declaration"),
            ("- v: !!object\n", "unsafeYAML"),
            (#"{"a":1,"a":2}"#, "duplicate"),
            ("id,amount\n001,\"unclosed", "quote")
        ] {
            let params = CJ.object(["text": .string(source)])
            let inspect = try FormatInvocation(profile: "data", action: "inspect", input: .object(["params": params]))
            let response = try await inspect.run([], directory: runnerFolder, check: {})
            #expect(response.result["valid"] == .bool(false))
            #expect(response.result["error"] == .string(code))
            #expect(response.bytes.isEmpty)
            let transform = try FormatInvocation(profile: "data", action: "transform",
                input: .object(["name": .string("copy.json"), "params": params]))
            await #expect(throws: ComponentAdapterError.invalid) {
                try await transform.run([], directory: runnerFolder, check: {})
            }
        }
        var data = Data("id,price\n00013,999999999999999999999.004\n00007,-0.005".utf8)
        for ext in ["json", "yaml", "xml", "csv"] {
            let job = try FormatInvocation(profile: "data", action: "transform", input: .object([
                "handle": .string(String(repeating: "b", count: 64)), "name": .string("copy." + ext)]))
            let reply = try await job.run([data], directory: runnerFolder, check: {})
            #expect(reply.result["count"] == .int(2))
            #expect(reply.result["rows"]?.list.first?["value"] == .string("00013"))
            if ext != "csv" {
                #expect(reply.result["fields"]?.list.last?["sum"] == .string("999999999999999999998.999"))
            } else {
                #expect(reply.result["warning"]?.text.contains("apostrophePrefix") == true)
            }
            data = reply.bytes
        }
    }

    @Test func actualPageApprovesOnlyTheStagedCopyAndChecksSourceIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await FileSaveFixture.make(root, transformProfile: "data", grants: ["list", "read"])
        let original = f.folder.appending(path: "items.csv")
        let source = Data("\u{feff}id,who,value,empty\r\n0007,\"陈\r\n同学\",1.00000000000000000000002,\r\n".utf8)
        try source.write(to: original)
        let listing = try await f.call("list")
        let handle = try #require(listing["data"]?["items"]?.list.first { $0["name"] == .string("items.csv") }?["handle"])
        let directory = try #require(listing["data"]?["directory"])
        let capacity = FormatCapacity()
        let runner = ComponentDelivery(testHostHandler: {
            try await FormatHost.execute($0, directory: runnerFolder, capacity: capacity)
        })
        let request = CJ.object(["handle": handle, "name": .string("copy.json"),
                                 "params": .object(["format": .string("csv")])])
        let reply = try await f.call("transform", request, delivery: runner)
        let file = try #require(reply["data"]?["file"])
        #expect(file["kind"] == .string("staged"))
        #expect(reply["data"]?["result"]?["preview"]?.text.contains("0007") == true)
        func create(_ name: String) -> CJ { .object(["name": .string(name), "handle": file, "directory": directory]) }
        let copy = f.output.appending(path: "copy.json")
        let id = UUID()
        let approval = try await f.call("create", create("copy.json"), id: id)
        #expect(approval["status"] == .string("waiting"))
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        await #expect(throws: (any Error).self) { try await f.call("approve", id: id, device: f.first) }
        let receipt = try await f.call("approve", id: id)
        #expect(receipt["data"]?["items"]?.list.first?["digest"] == file["digest"])
        let rows = try JSONDecoder().decode([[String: String]].self, from: Data(contentsOf: copy))
        #expect(rows == [["id": "0007", "who": "陈\r\n同学", "value": "1.00000000000000000000002", "empty": ""]])
        #expect(try Data(contentsOf: original) == source)
        await #expect(throws: ComponentAdapterError.conflict) { try await f.call("create", create("copy.json")) }
        let stale = UUID()
        _ = try await f.call("create", create("another.json"), id: stale)
        try Data("changed".utf8).write(to: original, options: .atomic)
        await #expect(throws: (any Error).self) { try await f.call("approve", id: stale) }
        #expect(!FileManager.default.fileExists(atPath: f.output.appending(path: "another.json").path))
    }
}
#endif
