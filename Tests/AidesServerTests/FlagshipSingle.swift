#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import struct Vapor.Abort

extension Flagship {
    /// External input controls text and a finite set of foreground choices
    /// only. Connector and Skill IDs must come from this run's installations.
    struct Single: Decodable, Sendable {
        let id: String
        let question: String
        let skill: String
        let tables: [String]
        var correction: Correction? = nil

        func check() throws {
            if let update = correction {
                guard [.steer,.queue].contains(update.mode), (1...1024).contains(update.text.utf8.count),
                      !update.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                    throw Failure.invalidFiles
                }
            }
            guard id.wholeMatch(of:/[a-zA-Z0-9_-]{1,64}/) != nil,
                  (1...2048).contains(question.utf8.count),
                  !question.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  skill == "none" || Package(rawValue:skill) != nil,
                  tables.count <= 2, Set(tables).count == tables.count,
                  tables.allSatisfy({ Package(rawValue:$0) != nil }) else { throw Failure.invalidFiles }
        }

        func apply(_ packages: [Fixture.Enabled], to selection: inout TurnSelection) throws {
            try check()
            guard Set(packages.map(\.package)) == Set(Package.allCases) else { throw Failure.invalidFiles }
            selection.skill = packages.first { $0.package.rawValue == skill }?.skill
            selection.approved = selection.skill.map { [$0] } ?? []
            for table in tables {
                guard let item = packages.first(where:{ $0.package.rawValue == table }) else { throw Failure.invalidFiles }
                selection.approved.append(item.connector)
            }
        }
    }

    struct Correction: Decodable, Sendable {
        let mode: ChatFollowUpMode
        let text: String
    }

    struct FollowUp: Codable {
        let mode: String
        var state = "noReceipt"
        var advertised: Bool?
        var step: Int?
        var receiptsBefore = 0
        var lookupsBefore = 0
        var operationGrant = false
        var status: Int?
        var newRuns = 0
        var newEntries = 0
        var newCalls = 0
    }

    typealias Intervene = @Sendable (ServerState,Int,Int) async throws -> FollowUp

    /// Only after Capture.inspect has decoded an actual committed component
    /// receipt. At this point the next provider request has already been sent.
    /// Observe the real host decision without editing the task or its projection.
    static func followUp(_ change:Correction, service:AidesService, owner:UUID,
                         claim:ClaimedReply, state:ServerState, step:Int, receipts:Int) async throws -> FollowUp {
        let projected = state.chatState(for:owner)
        guard let pin = state.context.requests[claim.run.id], pin.taskID == claim.run.id,
              let run = projected.tasks.first(where:{ $0.id == claim.run.id }),
              let model = projected.models.first(where:{ $0.id == run.modelID }),
              let route = ChatModelRoute(model,in:projected), let workspace = state.workspaceID,
              run.followUpAttemptID == pin.followUpTarget,
              receipts > 0, state.agentReceipts(run.id).count == receipts else { throw Failure.receipt }
        let request = ChatFollowUpRequest(workspaceID:workspace,chatID:claim.chatID,taskID:run.id,
            originMessageID:claim.origin,attemptID:run.followUpAttemptID,requestID:UUID(),
            mode:change.mode,text:change.text,expectedRoute:route,approveCloud:true,
            cloudPreferenceRevision:projected.settings.preferenceRevision)
        var result = FollowUp(mode:change.mode.rawValue)
        result.step = step
        result.advertised = run.followUpModes?.contains(change.mode) ?? true
        result.receiptsBefore = receipts
        result.lookupsBefore = pin.lookupCount ?? 0
        result.operationGrant = pin.basis?.operationGrants != nil
        do {
            let app = try await service.followUp(in:claim.chatID,input:request,deviceID:owner)
            guard let ack = app.chatFollowUps.first(where: {
                $0.taskID == run.id && $0.mode == change.mode && $0.text == change.text
            }) else { throw Failure.receipt }
            result.state = ack.status.rawValue
        } catch let failure as Abort {
            result.status = Int(failure.status.code)
            result.state = failure.status == .badRequest && failure.reason == "Follow-ups are unavailable for this task or message."
                ? "unsupported" : "rejected"
        }
        let after = await service.store.snapshot()
        result.newRuns = after.runs.count - state.runs.count
        result.newEntries = after.chatState(for:owner).chatFollowUps.count - projected.chatFollowUps.count
        result.newCalls = after.context.calls.count - state.context.calls.count
        return result
    }

    struct PairedMarkers: Codable {
        let matchedIDs: [String]
        let matchedDetails: [String]
        let titleCounts: [Int]

        init(_ text: String, table: Package) {
            let details = table == .tasks ? ["2027-04-01","2027-04-02","2027-04-03"] : ["Quartz","Drift","Spruce"]
            let value = text.lowercased()
            matchedIDs = table.ids.filter { value.contains($0.lowercased()) }
            matchedDetails = table.ids.indices.filter { value.contains(details[$0].lowercased()) }.map { table.ids[$0] }
            titleCounts = table.titles.map { value.components(separatedBy:$0.lowercased()).count - 1 }
        }
    }

    struct Grants: Codable {
        let selected: Bool
        let frozen: Bool
        let listCandidates: Int
    }

    // Pin a copy of each synthetic package's signed guide before the
    // runtime begins. This is comparison material, never a model input.
    static func guideBytes(_ sources:[Fixture.Enabled], in state:ServerState,
                           registry:ComponentRegistry) throws -> [String:Data] {
        var data = [String:Data]()
        for source in sources {
            guard let installed = state.installed?[source.key],
                  let binding = state.bindings?.first(where:{ $0.id == source.skill }),
                  let path = installed.manifest.entries.first(where:{
                      $0.0 == .skill && $0.1.id == binding.entry
                  })?.1.entry else { throw Failure.invalidFiles }
            let bytes = try ComponentRead.entry(installed,path:path,registry:registry)
            guard !bytes.isEmpty else { throw Failure.invalidFiles }
            data[source.package.rawValue] = bytes
        }
        return data
    }
}
#endif
