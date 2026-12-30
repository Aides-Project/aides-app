#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Opt-in, offline integration seam. No change to DialogueProbe or to a
/// host's accepted NewMessage. The separate approval is synthetic only.
extension ChatReaderTests {
    private struct Scenario: Decodable {
        let ask: String
        let turns: [[String]]
        let window: Int
        let scripts: [String]?
        let grant: Grant
        let direct: Bool?
        struct Grant: Decodable {
            let version: String
            let first, last: Int
            let approved: Bool
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_READER"] != nil))
    func replaySingleChat() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_READER"]))
        let data = try Data(contentsOf:root.appending(path:"story.json"))
        let scene = try JSONDecoder().decode(Scenario.self,from:data)
        let grant = scene.grant
        guard grant.version == "synthetic-reader-v1", (1...1024).contains(scene.turns.count),
              (1...scene.turns.count).contains(grant.first), (grant.first...scene.turns.count).contains(grant.last),
              [16384,32768,65536,131072].contains(scene.window), !scene.ask.isEmpty,
              scene.turns.allSatisfy({ $0.count == 2 && !$0[0].isEmpty && !$0[1].isEmpty })
        else { throw ProbeFailure.input }
        let exchange = ProbeExchange(folder:root, scripts:scene.scripts)
        let scratch = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:scratch) }
        var stage = "admission", steps = [[String:Any]]()
        var result = [String:Any]()
        do {
            let f = try await Fixture(root:scratch,turns:scene.turns,window:scene.window,lookup:true,ask:scene.ask)
            stage = "permission"
            if grant.approved { try await f.approve(grant.first...grant.last) }
            let reader = try await f.bind()
            var finish = scene.direct == true
            for step in 0...LookupLimits.callsPerRun {
                stage = "plan"
                let reply = finish || !LookupLimits.permitsCall(after:step)
                let plan = try await reader.handoff(reply ? .reply : .lookup).plan
                stage = "dispatch"
                let call = try await f.send(plan,reader:reader,answer:"",exchange:exchange,step:step)
                var fields: [String:Any] = ["purpose":plan.purpose.rawValue, "citations":plan.trace.sources.map(\.id),
                    "inputLimit":ContextBudget(model:f.model,purpose:plan.purpose).limit,
                    "estimated":ContextPurpose.estimatedCost(try plan.input.reviewableText())]
                if reply {
                    stage = "verify"
                    let snapshot = await f.snapshot().state
                    for source in plan.trace.sources {
                        guard case let .workspace(address,draft) = try f.gateway.resolveCitation(f.claim.run.id,key:source.id,
                            device:f.owner,in:snapshot), address.location == source.location else { throw ProbeFailure.receipt }
                        let original = try await f.gateway.readWorkspace(address,caller:.page(device:f.owner,draft:draft),in:snapshot)
                        guard let input = plan.input.blocks.first(where:{ $0.citation == source.id }),
                              input.text.utf8.elementsEqual(original.utf8) else { throw ProbeFailure.receipt }
                    }
                    fields["verifiedSources"] = plan.trace.sources.count
                    result["lookups"] = snapshot.consumedLookups(for:f.claim.run.id)
                    result["answer"] = snapshot.app.chats.first(where:{ $0.id == f.claim.chatID })?.messages.last?.text
                    stage = "complete"
                } else {
                    stage = "read"
                    let receipt = try await reader.read(call)
                    fields["result"] = receipt.result.rawValue
                    fields["positions"] = receipt.positions
                    fields["hits"] = receipt.hits
                    fields["nextStartAt"] = receipt.nextStartAt
                    finish = receipt.result == .answer || (receipt.result == .originals && receipt.positions.count == grant.last-grant.first+1)
                }
                steps.append(fields)
                try JSONSerialization.data(withJSONObject:fields,options:.sortedKeys)
                    .write(to:exchange.file(step,"receipt"),options:.withoutOverwriting)
                if reply { break }
            }
        } catch is CancellationError { throw CancellationError() }
        catch let reason as ChatReadAccess.Failure { result["stopped"] = reason.rawValue }
        catch { result["stopped"] = ScopeComparison.failure(error) }
        result["stage"] = stage
        result["frames"] = steps
        try JSONSerialization.data(withJSONObject:result,options:.sortedKeys)
            .write(to:root.appending(path:"result.json"),options:.withoutOverwriting)
    }
}
#endif
