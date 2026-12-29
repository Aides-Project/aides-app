#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentReadScopeTests {
    private actor Worker {
        let solo: Bool
        let mode: String
        var proposed = false
        var wrongTableOffered = false
        var sawExtra = false
        var child = false
        var matched = false
        init(_ solo: Bool, _ mode: String) { self.solo = solo; self.mode = mode }
        func reply(_ body: Data) throws -> String {
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String:Any])
            let instructions = try #require(object["instructions"] as? String)
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let ids = frame.pages.flatMap(\.ids)
            if !ids.isEmpty {
                matched = matched || ids.contains("N17")
                sawExtra = sawExtra || ids.contains { $0 != "N17" }
            }
            if instructions.contains("Read-only subagent") {
                child = true
                return #"{"report":"Checked the selected row","quotes":["Kite"]}"#
            }
            if instructions.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            if !frame.reads.isEmpty || instructions.contains("Next step only.") {
                let stop = #"{"action":"answer"}"#
                if proposed { return stop }
                if frame.reads.contains(where: { $0.name.contains("Tasks") }) { wrongTableOffered = true }
                guard let op = frame.reads.first(where: { $0.name.contains(mode == "other" ? "Tasks" : "Notes") }) else { return stop }
                proposed = true
                var input: [String:Any] = ["limit":2]
                if mode != "broad" { input["filter"] = ["title":mode == "different" ? "Lake" : "Kite"] }
                var read: [String:Any] = ["input":input,"handle":op.handle]
                if solo { read["op"] = "read_operation" }
                else { read["goal"] = "Check the selected record" }
                return String(decoding:try JSONSerialization.data(withJSONObject:[solo ? "requests":"spawn":[read]]),as:UTF8.self)
            }
            return "Controlled reply."
        }
    }

    @Test(arguments: [true, false], ["tasks", "notes"])
    func aMissingNamedSourceDoesNotGrantAPartialComparison(_ solo: Bool, _ grants: String) async throws {
        let worker = Worker(solo, grants == "tasks" ? "other" : "exact")
        let report = try await SubagentFixture.run(SubagentIntegrationTests.question, grants: grants, solo: solo) {
            try await worker.reply($0)
        }
        let proposed = await worker.proposed
        let child = await worker.child
        #expect(!proposed && !child)
        #expect(report.calls.allSatisfy { $0.purpose != .lookup && $0.subagent == nil })
        #expect(report.events.allSatisfy { $0.subagents == nil })
        #expect(report.receipts.isEmpty)
    }

    @Test(arguments: [true,false], ["exact","broad","different","other","unclear"])
    func checkTheSameReadBeforeDelegation(_ solo: Bool, _ mode: String) async throws {
        let worker = Worker(solo,mode)
        let question = mode == "unclear" ? "Check the list for Kite." : "Check Notes for Kite."
        let report = try await SubagentFixture.run(question,solo:solo) { try await worker.reply($0) }
        let exact = mode == "exact"
        let menu = await worker.wrongTableOffered
        let proposed = await worker.proposed
        let extra = await worker.sawExtra
        let matched = await worker.matched
        let child = await worker.child
        let stores = report.receipts.map(\.package)
        print("scope-pair solo=\(solo) mode=\(mode) other=\(menu) proposal=\(proposed) receipts=\(stores.count) extra=\(extra) matched=\(matched) child=\(child)")
        #expect(!menu && !extra)
        #expect(proposed == (mode != "other" && mode != "unclear"))
        #expect(stores == (exact ? ["notes"] : []))
        #expect(matched == exact)
        #expect(child == (!solo && exact))
        if exact { #expect(report.status == .completed) }
    }
}
#endif
