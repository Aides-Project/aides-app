import AidesCore
import Foundation

/// Never Codable. The durable receipt retains only the original commitments
/// and effect state. Restart cannot silently re-fetch an approved mail item.
struct MailTurn: Sendable {
    // The existing private receipt marker is shared with log excerpts.
    // This flag is set only by the gateway, never decoded from payloads.
    let log: Bool
    let binding: UUID
    var driveUse: DriveTurn?
    private let gmailAgent: Bool
    var gmailSubmission: UUID?
    let stamp: String
    let expires: Date
    let deadline = ContinuousClock.now + .seconds(900)
    let installationGeneration: UUID?
    var pending = [UUID:[String:CJ]]()
    var evidence = [UUID:CJ]()
    var reply: String?
    var drive = DriveAgentReferences()

    init(_ binding: ComponentBinding, request: ContextRequest, state: ServerState, log: Bool = false) throws {
        self.log = log
        self.binding = binding.id
        gmailAgent = binding.entry == "gmailagent"
        if binding.entry == DriveUse.agent { driveUse = DriveTurn() }
        installationGeneration = state.installed?[binding.component]?.generation
        stamp = try state.actionStamp(request)
        expires = Date.now.addingTimeInterval(900)
    }

    func active(_ task: UUID, in state: ServerState) -> Bool {
        guard expires > Date.now, deadline > .now, let pin = state.context.requests[task], let basis = pin.basis,
              let binding = try? state.activeBinding(binding), let package = state.installed?[binding.component],
              let settings = state.components.settings[binding.id],
              let run = state.runs.first(where: { $0.id == task }),
              let model = state.app.models.first(where: { $0.id == pin.modelID }),
              (try? state.validateRequest(run,model:model)) != nil,
              basis.componentEpoch == state.components.areaEpochs?[binding.area],
              installationGeneration != nil, package.generation == installationGeneration,
              basis.bindings[binding.id.uuidString] == (try? TaskBasis.fingerprint(binding)),
              basis.operationGrants?[binding.id.uuidString] == (try? state.agentGrant(binding,settings)),
              stamp == (try? state.actionStamp(pin)) else { return false }
        if log {
            return state.devices?.host != nil && (try? state.requirePairedDevice(pin.deviceID)) != nil &&
                basis.target.provider.isLocal &&
                basis.selectedConnectors?.contains(binding.id) == true && settings["connection"] == nil &&
                settings["operations"]?.strings.contains("extract") == true &&
                package.definition(binding)?["operations"]?.list.contains {
                    $0["id"] == .string("extract") && $0["execution"].map(LogHost.extract) == true
                } == true
        }
        guard let connection = settings["connection"]?.uuid,
              let row = state.components.connections[connection], let account = try? HostAccount.decode(row),
              !account.expired, (try? account.validateOwner(in:state)) != nil else { return false }
        return true
    }

    func permits(_ binding: UUID, operation: String, input: CJ) -> Bool {
        guard !log, self.binding == binding else { return false }
        if let driveUse { return pending.isEmpty && driveUse.permits(operation,input:input,evidence:evidence) }
        // A model that saw mail may only refer to exact versions from this
        // approved result. No arbitrary strings to another service or dataset.
        if gmailAgent {
            guard gmailSubmission == nil else { return false }
            // Never continue planning after extracting message contents or
            // mutating a message. A draft is a reviewed external disclosure.
            let found = evidence.values.filter { $0["items"]?.arrayValue != nil }
            let drafts = evidence.values.filter { $0["status"] == .string("verified") && $0["id"]?.stringValue != nil }
            if operation == "draft" {
                return evidence.count == found.count && found.count <= 1 && (try? GmailMCPMail.proposal(input)) != nil
            }
            if !drafts.isEmpty {
                guard drafts.count == 1, found.count <= 1, evidence.count == drafts.count + found.count,
                      let draft = drafts.first, let fields = input.objectValue,
                      draft["id"] == input["id"], draft["version"] == input["version"] else { return false }
                if found.isEmpty {
                    return operation == "send" && Set(fields.keys) == ["id","version"]
                }
                return ["reply","forward"].contains(operation)
                    && Set(fields.keys) == ["id","version","sourceID","sourceVersion"]
                    && found.first?["items"]?.list.contains {
                        $0["id"] == input["sourceID"] && $0["version"] == input["sourceVersion"]
                    } == true
            }
        }
        if evidence.isEmpty { return operation == "find" }
        guard ["extract","change","trash"].contains(operation),
              let id = input["id"]?.stringValue, let version = input["version"]?.stringValue,
              let fields = input.objectValue, Set(fields.keys).isSubset(of:["id","version","change"]),
              operation == "change" ? ["read","unread","star","unstar","archive","restore"].contains(input["change"]?.text)
                                    : input["change"] == nil else { return false }
        return evidence.values.contains { value in
            value["items"]?.list.contains { $0["id"] == .string(id) && $0["version"] == .string(version) } == true
        }
    }
}

extension ServerState {
    mutating func retainMailReview(_ pending: inout [String:CJ], id: UUID, binding: ComponentBinding,
                                   request: ContextRequest, log: Bool = false) throws {
        let task = request.taskID
        var turn = try context.mail[task] ?? MailTurn(binding,request:request,state:self,log:log)
        guard turn.log == log, turn.active(task,in:self), turn.binding == binding.id else { throw ComponentAdapterError.denied }
        if turn.driveUse != nil {
            guard let payload = pending["payload"], let operation = payload["operation"]?.stringValue,
                  let input = payload["input"], turn.permits(binding.id,operation:operation,input:input)
            else { throw ComponentAdapterError.denied }
        }
        var privateFields = [String:CJ]()
        for field in ["payload","summary","review"] { privateFields[field] = pending.removeValue(forKey:field) }
        turn.pending[id] = privateFields
        context.mail[task] = turn
        pending["mail"] = .bool(true)
    }

    func mailDisplay(_ message: Message) -> Message {
        guard message.role == .assistant, let turn = context.mail[message.id], let text = turn.reply,
              turn.active(message.id, in:self) else { return message }
        return Message(text,role:.assistant,now:message.createdAt,id:message.id)
    }

    /// Volatile approval details must never be reconstructed from a digest.
    /// Unknown effects are deliberately left for manual reconciliation.
    var interruptedMailApprovals: Set<UUID> {
        let reviews = Set(components.receipts.values.compactMap { row -> UUID? in
            guard row["mail"] == .bool(true), row["status"] == .string("waiting"),
                  let task = row["task"]?.uuid, context.mail[task] == nil else { return nil }
            return task
        })
        return Set(runs.compactMap { run in
            reviews.contains(run.id) && (run.status == .queued || run.status == .waiting && run.error == "componentApproval")
                ? run.id : nil
        })
    }

    mutating func pruneMail() {
        for (task,turn) in context.mail where !turn.active(task,in:self) { context.mail[task] = nil }
        if context.mail.count > 32 {
            for (id,_) in context.mail.sorted(by: { $0.value.expires < $1.value.expires }).prefix(context.mail.count - 32) {
                context.mail[id] = nil
            }
        }
    }
}
