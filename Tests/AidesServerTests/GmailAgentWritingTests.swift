#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension GmailMCPTests {
    static func answerWriting(_ prompt: ServiceApprovalPrompt, trial: String, peer: Peer,
                              address: ServiceApprovals.Address) async throws {
        let local = prompt.provider == "Aides · Gmail"
        if local {
            #expect(prompt.gmailBodyBytes == "Synthetic body".utf8.count)
            #expect(prompt.choices.map(\.id) == ["DENY_ONCE","ALLOW_ONCE"])
            #expect(prompt.message.contains("From / 发件人: owner@example.invalid"))
            #expect(prompt.message.contains("Cc / 抄送: copy@example.invalid"))
            #expect(prompt.message.contains("Bcc / 密送: —") && prompt.message.contains("Synthetic body"))
            if prompt.tool == "Aides · Send" {
                if trial == "remembered" { try Data().write(to:peer.root.appending(path:"remembered")) }
                if trial == "reply" || trial == "forward" || trial == "sourceEdited" {
                    #expect(prompt.message.contains("Reply-To: team@example.invalid"))
                    #expect(prompt.message.contains("Safe message"))
                }
                if trial == "stale" { try Data().write(to:peer.root.appending(path:"edited")) }
            } else {
                #expect(prompt.tool == "Aides · Draft")
            }
        } else {
            #expect(prompt.gmailBodyBytes == nil)
            #expect(prompt.provider == "Google · Gmail")
            #expect(prompt.message == "**Preview**\nOriginal")
            if ["send_message","reply","forward"].contains(prompt.tool) {
                try Data().write(to:peer.root.appending(path:trial))
            }
        }
        let deny = (trial == "denyGoogle" && prompt.tool == "send_message") ||
            (trial == "denyDraft" && prompt.tool == "Aides · Draft") ||
            (trial == "denySend" && prompt.tool == "Aides · Send")
        let answer = ServiceApprovalAnswer(id:prompt.id,operationID:prompt.operationID,choice:deny ? "DENY_ONCE" : "ALLOW_ONCE")
        try await ServiceApprovals.shared.answer(answer,at:address)
    }

    static func verifyWriting(_ trial: String, task: UUID, peer: Peer, latest: () async -> ServerState,
                              approve: (String,CJ) async throws -> Void, replay: (String,CJ) async throws -> Void) async throws {
        let reply = ["reply","badReplyTo"].contains(trial)
        let forward = ["forward","injected","sourceEdited"].contains(trial)
        let operation = reply ? "reply" : forward ? "forward" : "send"
        let success = ["send","reply","forward","remembered"].contains(trial)
        let uncertain = ["lost","lostConfirmation","misdirected"].contains(trial)
        var fields = [String:CJ]()
        if reply || forward {
            try await approve("find",.object(["keyword":.string("Agenda")]))
            let hit = try #require(await latest().context.mail[task]?.evidence.values.first?["items"]?.list.first)
            fields["sourceID"] = hit["id"]
            fields["sourceVersion"] = hit["version"]
        }
        let proposed: CJ = .object(["to":.string(reply && trial != "badReplyTo" ? "team@example.invalid" : "a@example.invalid"),
            "cc":.string("copy@example.invalid"),"subject":.string(reply ? "Re: Agenda m0" : forward ? "Fwd: Agenda m0" : "Hello"),
            "body":.string("Synthetic body")])
        if trial == "denyDraft" {
            await #expect(throws:(any Error).self) { try await approve("draft",proposed) }
            #expect(!FileManager.default.fileExists(atPath:peer.root.appending(path:"draft").path))
            #expect(peer.calls == 0)
            return
        }
        try await approve("draft",proposed)
        let state = await latest()
        let turn = try #require(state.context.mail[task])
        let draft = try #require(turn.evidence.values.first(where:{ $0["id"] != nil }))
        #expect(draft.objectValue?.count == 3 && draft["status"] == .string("verified"))
        fields["id"] = draft["id"]
        fields["version"] = draft["version"]
        let input = CJ.object(fields)
        #expect(turn.permits(turn.binding,operation:operation,input:input))
        fields["version"] = .string("changed")
        #expect(!turn.permits(turn.binding,operation:operation,input:.object(fields)))
        if trial == "injected" { try Data().write(to:peer.root.appending(path:"injected")) }
        if success {
            try await approve(operation,input)
        } else {
            await #expect(throws:(any Error).self) { try await approve(operation,input) }
        }
        let final = await latest()
        let row = try #require(final.agentReceipts(task).first(where: { $0.1["operation"] == .string(operation) })?.1)
        #expect(row["status"] == .string(success ? "ok" : uncertain ? "unknown" : "failed"))
        #expect(FileManager.default.fileExists(atPath:peer.root.appending(path:"sent").path) == (success || uncertain))
        if success {
            #expect(row["evidence"] == .object(["status":.string("accepted")]))
        }
        if success || uncertain {
            #expect(final.context.mail[task]?.permits(turn.binding,operation:operation,input:input) == false)
            let count = peer.calls
            await #expect(throws:ComponentAdapterError.denied) { try await replay(operation,input) }
            #expect(count == peer.calls)
        }
        for bytes in try [final.workspaceSnapshot()] + Array(final.workspaceRows().values) {
            let text = String(decoding:bytes,as:UTF8.self)
            for marker in ["Synthetic body","team@example.invalid","copy@example.invalid","Safe message","Preview**",
                           "ALLOW_ONCE","requestBinding","synthetic-mcp-access"] {
                #expect(!text.contains(marker))
            }
        }
    }
}
#endif
