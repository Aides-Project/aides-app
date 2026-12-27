import AidesCore
import Foundation
import Vapor

extension AidesService {
    func commandDisplays(_ task: UUID, request: CommandDisplayRequest, device: UUID,
                         now: Date = .now) async throws -> [CommandDisplay] {
        try await store.inspect { state, tx in
            let denied = Abort(.notFound, reason: "Command output unavailable.")
            _ = try Policy().page(device, in: state)
            guard request.operationID != nil || (request.purpose == .display || request.purpose == .summary),
                  request.purpose != .testCases || request.captureID != nil,
                  request.captureID == nil || request.operationID != nil,
                  let run = state.runs.first(where: { $0.id == task && $0.chatID == request.chatID }),
                  let pin = state.context.requests[task], pin.taskID == task, pin.origin == run.inputMessageID,
                  pin.scope.workspaceID == state.workspaceID, pin.scope.chatID == request.chatID,
                  let chat = state.app.chats.first(where: { $0.id == run.chatID && $0.archivedAt == nil }),
                  chat.areaID == pin.scope.areaID, chat.projectID == pin.scope.projectID,
                  (try? run.acceptedInput(in: chat, request: pin)) != nil, pin.needsNewApproval != true,
                  pin.basis?.target.provider.isLocal == true, state.context.mail[task] == nil else { throw denied }
            try state.requirePairedDevice(pin.deviceID)
            let ledger = TaskLedger(tx)
            if let expected = request.context {
                guard let event = try ledger.summary(task)?.display,
                      event.taskID == task, event.chatID == request.chatID, event.status == run.status,
                      expected.matches(event), expected.workspaceID == state.workspaceID,
                      expected.origin == pin.origin,
                      request.purpose == .summary || request.captureID != nil else { throw denied }
            }
            let cache = state.context.commandOutputs
            if pin.projectWork != nil {
                guard let id = request.operationID,
                      let live = try? Policy().current(pin, in: state),
                      let entry = try ledger.operations(run, in: state).entries.first(where: {
                          $0.operation.id == id && $0.operation.action == .validate
                      }), entry.payloadDigest == live.digest,
                      let row = cache.read(id, task: task, fingerprint: entry.fingerprint, now: now),
                      row.attemptID == entry.attempt,
                      request.captureID == nil || request.captureID == row.display.captureID,
                      row.display.program == (entry.operation.environment == .seatbelt ? .macCheck : .linuxCheck),
                      row.display.exitCode == entry.exitCode, row.digest == entry.outputDigest else { throw denied }
                if let actor = entry.approver { try state.requirePairedDevice(actor) }
                try live.recheck()
                switch (entry.status, row.display.outcome) {
                case (.verified, .exited), (.failed, .timedOut), (.failed, .limit), (.failed, .unavailable):
                    return [row.display.forPurpose(request.purpose)]
                case (.unknown, .cancelled) where run.status == .cancelled: return [row.display.forPurpose(request.purpose)]
                default: throw denied
                }
            }
            guard request.purpose != .testCases else { throw denied }
            var outputs = [CommandDisplay]()
            for (id, receipt) in state.agentReceipts(task) {
                guard request.operationID == nil || request.operationID == id,
                      let fingerprint = receipt["digest"]?.stringValue,
                      let row = cache.read(id, task: task, fingerprint: fingerprint, now: now),
                      request.captureID == nil || request.captureID == row.display.captureID,
                      receipt["device"]?.uuid == pin.deviceID, let actor = receipt["approver"]?.uuid,
                      (try? state.requirePairedDevice(actor)) != nil,
                      let key = receipt["binding"]?.uuid, let binding = try? state.activeBinding(key),
                      binding.version == receipt["version"]?.intValue, binding.generation == receipt["generation"]?.uuid,
                      let descriptor = try? Policy().agentAction(pin, binding: binding, payload: receipt, id: id, in: state),
                      let execution = descriptor["execution"], execution["adapter"] == .string("cli"),
                      let program = CommandDisplay.Program(execution: execution), row.display.program == program
                else { continue }
                switch receipt["status"]?.text {
                case "ok" where row.display.outcome == .exited && row.display.exitCode == 0:
                    outputs.append(row.display.forPurpose(request.purpose))
                case "unknown", "failed":
                    // Never release bytes from an unsuccessful component request.
                    if row.display.outcome != .exited || (row.display.exitCode != 0 &&
                        row.display.output.isEmpty && row.display.standardError == "") {
                        outputs.append(row.display.forPurpose(request.purpose))
                    }
                default: break
                }
            }
            if request.operationID != nil && outputs.count != 1 { throw denied }
            return outputs
        }
    }
}

extension CommandDisplay.Program {
    init?(execution: CJ) {
        guard let command = execution["program"]?.stringValue,
              let args = try? execution.adapterStrings("arguments"),
              ComponentExecutionContract.allowsProgram(command, arguments: args) else { return nil }
        switch command {
        case "/bin/pwd": self = args.isEmpty ? .location : .physicalLocation
        case "/bin/ls": self = .entries
        default: return nil
        }
    }
}

private extension CommandDisplay {
    func forPurpose(_ purpose: CommandDisplayRequest.Purpose) -> Self {
        let includeLogs = purpose == .display || purpose == .copy
        return Self(id: id, program: program, outcome: outcome, milliseconds: milliseconds, exitCode: exitCode,
                    output: includeLogs ? output : "", standardError: includeLogs ? standardError : nil,
                    truncated: truncated, redacted: redacted, expiresAt: expiresAt,
                    junit: purpose == .testCases ? junit : junit?.summary, captureID: captureID)
    }
}
