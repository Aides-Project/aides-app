import AidesCore
import Foundation
import Observation

/// Independent, panel-local reads. Editing unrelated fields must not cancel
/// a slow picker or restart an earlier request. Collapsing a disclosure drops
/// both its projection and its task, including late A → B → A responses.
@MainActor @Observable
final class InboxSourceReads {
    private var pending = [String:Task<Void,Never>]()
    private(set) var data = [String:ComponentJSON]()
    private(set) var failures = [String:String]()
    var loading: Bool { !pending.isEmpty }

    func seedReplyIdentity(_ value: ComponentJSON) {
        pending.removeValue(forKey:"identities")?.cancel()
        failures["identities"] = nil
        data["identities"] = value
    }

    func reset() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
        data.removeAll()
        failures.removeAll()
    }

    func update(_ visible: Set<String>, page: ComponentPage,
                invoke: @escaping @MainActor (ComponentJSON) async throws -> ComponentJSON,
                revoke: @escaping @MainActor () async -> Void) {
        let wanted = visible.subtracting(["inbox"])
        for id in pending.keys where !wanted.contains(id) {
            pending.removeValue(forKey:id)?.cancel()
        }
        data = data.filter { wanted.contains($0.key) }
        failures = failures.filter { wanted.contains($0.key) }
        for source in page.sources {
            let id = source.fieldID
            guard wanted.contains(id), pending[id] == nil, data[id] == nil, failures[id] == nil else { continue }
            pending[id] = Task {
                defer { if !Task.isCancelled { pending[id] = nil } }
                let name = page.localize(source.fieldName)
                do {
                    try Task.checkCancellation()
                    let response = try await invoke(source)
                    try Task.checkCancellation()
                    guard response.text("status") != "denied" else {
                        throw ServerError.response(status:403,message:L10n.text("Permission denied."))
                    }
                    guard ["ok","success","empty"].contains(response.text("status")), let result = response["data"]
                    else { throw ServerError.invalidResponse }
                    if let status = result["status"]?.stringValue, !["ok","empty","partial"].contains(status) {
                        failures[id] = name + " · " + (InboxAccount.notice(for:result) ?? L10n.text("Operation unavailable."))
                        return
                    }
                    data[id] = result
                    if result.text("status") == "partial" || result.flag("partial") {
                        failures[id] = name + " · " + L10n.text("Some results are incomplete.")
                    }
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError) else { return }
                    if case let ServerError.response(status,_) = error, [401,404].contains(status) {
                        pending[id] = nil
                        await revoke()
                        return
                    }
                    failures[id] = name + " · " + ExternalServiceState.operationError(error)
                }
            }
        }
    }
}
