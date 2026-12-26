import AidesCore
import Foundation

/// Never Codable. Only local approval and effect state survive a restart.
/// The workspace cannot silently re-fetch an approved item.
struct MailTurn: Sendable {
    // The existing private receipt marker is shared with log excerpts.
    // This flag is set only by the gateway, never decoded from payloads.
    let log: Bool
    let serviceUse: ServiceModelUse?
    let binding: UUID
    var driveUse: DriveTurn?
    private let gmailAgent: Bool
    var gmailSubmission: UUID?
    let stamp: String
    let expires: Date
    let deadline: ContinuousClock.Instant
    let installationGeneration: UUID?
    var pending = [UUID:[String:CJ]]()
    var evidence = [UUID:CJ]()
    var reply: String?
    var drive = DriveAgentReferences()
    let workspaceMail = WorkspaceMailIndex()

    init(_ binding: ComponentBinding, request: ContextRequest, state: ServerState, log: Bool = false,
         serviceUse: ServiceModelUse? = nil) throws {
        self.serviceUse = serviceUse
        self.log = log
        self.binding = binding.id
        gmailAgent = binding.entry == "gmailagent"
        if binding.entry == DriveUse.agent { driveUse = DriveTurn() }
        installationGeneration = state.installed?[binding.component]?.generation
        stamp = try state.actionStamp(request)
        // The first grant fixes the maximum lifetime. An approval, retry or
        // later read cannot extend either the task or the reviewed tool lease.
        let now = Date.now
        var end = now.addingTimeInterval(900)
        let review = gmailAgent ? GmailAgentReview.installed?.firstObtained :
            driveUse != nil ? GoogleDriveAgentReview.installed?.firstObtained : nil
        if let review { end = min(end,review.addingTimeInterval(30 * 86_400)) }
        if let id = state.components.settings[binding.id]?["connection"]?.uuid,
           let expiry = state.components.connections[id]?["expiresAt"]?.intValue {
            end = min(end,Date(timeIntervalSince1970:Double(expiry)))
        }
        if let serviceUse { end = min(end, serviceUse.grant.expiresAt) }
        expires = end
        deadline = .now + .seconds(max(0,end.timeIntervalSince(now)))
    }

    // The deadline is fixed before the first access. Pagination, approvals
    // and retries cannot extend it. Capture no user data in the cleanup task.
    static func scheduleExpiry(_ task: UUID, store: StateStore<ServerState>) {
        Task { [weak store] in
            guard let deadline = await store?.snapshot().context.mail[task]?.deadline else { return }
            do { try await Task.sleep(until:deadline,clock:.continuous) } catch { return }
            while let store, await store.snapshot().context.mail[task]?.deadline == deadline {
                do {
                    try await store.update { state in
                        guard state.context.mail[task]?.deadline == deadline else { return }
                        state.discardMail(task)
                        state.revise()
                    }
                    return
                } catch {
                    do { try await Task.sleep(for:.seconds(30)) } catch { return }
                }
            }
        }
    }

    func active(_ task: UUID, in state: ServerState) -> Bool {
        if gmailAgent && !GmailAgentReview.available() { return false }
        if driveUse != nil && !GoogleDriveAgentReview.available() { return false }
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
        if let serviceUse {
            guard !gmailAgent, driveUse == nil, !log,
                  (try? serviceUse.check(binding, basis: basis, in: state)) != nil else { return false }
            if settings["connection"] == nil { return serviceUse.operation["connection"] == nil }
        }
        if (gmailAgent || driveUse != nil) && !ContentUse.localGoogleModel(basis) { return false }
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
              account.id == connection, !account.expired, (try? account.validateOwner(in:state)) != nil,
              (try? state.requireActiveConnection(connection)) != nil else { return false }
        return true
    }

    /// Recovery never needs a query, content-derived digest or provider
    /// confirmation counters. Keep the operation UUID as an idempotency
    /// tombstone and enough local metadata to reconcile uncertain effects.
    static func durableReceipt(_ fields: [String:CJ]) -> CJ {
        let permitted: Set<String> = ["mail","source","task","binding","status","timestamp",
            "device","executionDevice","approver","decisionTime","serviceApprovers"]
        return .object(fields.filter { permitted.contains($0.key) })
    }

    func permits(_ binding: UUID, operation: String, input: CJ) -> Bool {
        guard serviceUse == nil, !log, self.binding == binding else { return false }
        if let driveUse { return pending.isEmpty && driveUse.permits(operation,input:input,evidence:evidence) }
        // A model that saw mail may only refer to exact versions from this
        // approved result. No arbitrary strings to another service or dataset.
        if gmailAgent {
            guard gmailSubmission == nil else { return false }
            // Never continue planning after extracting message contents or
            // mutating a message. A draft is a reviewed external disclosure.
            let found = evidence.values.filter { $0["items"]?.arrayValue != nil }
            let drafts = evidence.values.filter { $0["status"] == .string("verified") && $0["id"]?.stringValue != nil }
            guard found.count <= 1, drafts.count <= 1,
                  evidence.count == found.count + drafts.count else { return false }
            if operation == "draft" {
                return drafts.isEmpty && (try? GmailMCPMail.proposal(input)) != nil
            }
            if !drafts.isEmpty {
                guard let draft = drafts.first, let fields = input.objectValue,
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
                                   request: ContextRequest, log: Bool = false,
                                   serviceUse: ServiceModelUse? = nil) throws {
        let task = request.taskID
        if context.mail[task] != nil && (serviceUse != nil || context.mail[task]?.serviceUse != nil) {
            throw ComponentAdapterError.denied
        }
        var turn = try context.mail[task] ?? MailTurn(binding, request: request, state: self,
                                                     log: log, serviceUse: serviceUse)
        guard turn.log == log, turn.active(task,in:self), turn.binding == binding.id else { throw ComponentAdapterError.denied }
        if turn.driveUse != nil || binding.entry == "gmailagent" {
            // Recheck in the transaction that reserves the approval. Two
            // concurrent proposals must not reuse the same search result.
            guard turn.pending.isEmpty, let payload = pending["payload"], let operation = payload["operation"]?.stringValue,
                  let input = payload["input"], turn.permits(binding.id,operation:operation,input:input)
            else { throw ComponentAdapterError.denied }
        }
        var privateFields = [String:CJ]()
        for field in ["payload","summary","review"] { privateFields[field] = pending.removeValue(forKey:field) }
        turn.pending[id] = privateFields
        context.mail[task] = turn
        pending["mail"] = .bool(true)
    }

    func mailDisplay(_ message: Message, chatID: UUID, deviceID: UUID) -> Message {
        guard message.role == .assistant, let turn = context.mail[message.id], let text = turn.reply,
              context.requests[message.id]?.deviceID == deviceID,
              runs.contains(where: { $0.id == message.id && $0.chatID == chatID && $0.status == .completed }),
              (try? requirePairedDevice(deviceID)) != nil,
              turn.active(message.id, in:self) else { return message }
        return message.displaying(text,until:turn.expires)
    }

    /// A vanished private grant cannot be reconstructed from a receipt.
    /// Preserve uncertain effects for manual reconciliation without replay.
    mutating func discardMail(_ task: UUID) {
        if context.mail.removeValue(forKey:task)?.reply != nil {
            // Force sync clients to replace a previously displayed answer.
            context.replyRevision = nil
        }
        guard let index = runs.firstIndex(where:{ $0.id == task && !$0.status.isTerminal }) else { return }
        let uncertain = components.receipts.values.contains {
            $0["task"]?.uuid == task && ["dispatching","unknown"].contains($0["status"]?.text)
        }
        if uncertain {
            finishAgentReceipts(task)
            transitionRun(at:index,to:.waiting)
            runs[index].error = "componentUnknown"
        } else {
            transitionRun(at:index,to:.cancelled)
            runs[index].error = "Private review expired. Start a new request."
        }
        runs[index].updatedAt = .now
        discardChatAttachments(for:task)
    }

    var interruptedMailApprovals: Set<UUID> {
        let missing = Set(components.receipts.values.compactMap { row -> UUID? in
            guard row["mail"] == .bool(true), let task = row["task"]?.uuid,
                  context.mail[task] == nil else { return nil }
            return task
        })
        return Set(runs.compactMap { run in
            guard !run.status.isTerminal, run.error != "componentUnknown", missing.contains(run.id) else { return nil }
            return run.id
        })
    }

    mutating func pruneMail(restarting: Bool = false) {
        if restarting {
            for task in interruptedMailApprovals { discardMail(task) }
        }
        for (task,turn) in context.mail where !turn.active(task,in:self) { discardMail(task) }
        if context.mail.count > 32 {
            for (id,_) in context.mail.sorted(by: { $0.value.expires < $1.value.expires }).prefix(context.mail.count - 32) {
                discardMail(id)
            }
        }
    }
}
