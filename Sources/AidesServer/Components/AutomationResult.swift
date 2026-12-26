import AidesCore
import Foundation

extension AutomationRule {
    /// Recorded at publication and rechecked at delivery. A legacy result has
    /// no pin. Failed refreshes and reused private snapshots cannot grant one.
    func resultPin(in state: ServerState) throws -> String {
        let denied = ComponentAdapterError.denied
        let grant = try state.activeBinding(binding)
        guard let value = result, notification == nil, trigger != .record,
              let settings = state.components.settings[binding],
              let definition = state.installed?[grant.component]?.definition(grant),
              let operations = definition["operations"]?.list,
              let op = operations.first(where: { $0["id"] == .string(operation) }),
              let execution = op["execution"], let schema = op["output"],
              SelectionSourceGrant.mayRetain(grant, settings: settings, original: definition, in: state)
        else { throw denied }

        if model == nil {
            try ComponentSchema.check(value, schema, strict: false)
        } else {
            guard value.stringValue != nil, call != nil else { throw denied }
        }

        // Only host-validated, read-only business results are eligible. Never
        // share a document, a file grant, a checkpoint or script child data.
        func verifyStorage(_ read: CJ) throws {
            guard let e = read["execution"], e["adapter"] == .string("storage"),
                  ["list", "get", "summary"].contains(e["action"]?.text ?? ""),
                  read["effects"] == .array([.string("read")]),
                  let name = read["id"]?.stringValue, settings["operations"]?.strings.contains(name) == true,
                  try state.grantedDataset(grant, execution: e).copiesVerified != false else { throw denied }
        }
        var pins = [workspace.uuidString, area.uuidString, id.uuidString, lock, String(version),
                    try TaskBasis.fingerprint(value)]
        switch execution["adapter"]?.text {
        case "storage":
            try verifyStorage(op)
        case "javascript":
            guard let reads = execution["reads"]?.strings, !reads.isEmpty else { throw denied }
            for name in reads {
                guard let child = operations.first(where: { $0["id"] == .string(name) }),
                      OperationEligibility.permits(child, "script") else { throw denied }
                try verifyStorage(child)
            }
        case "http":
            guard network == true, execution["refresh"] == .bool(true),
                  execution["method"] == .string("GET"), execution["map"]?.objectValue != nil,
                  let time = lastRefresh, time > 0 else { throw denied }
            pins.append(String(time))
        case "host":
            // Unknown or restricted adapters keep their original subscriber.
            // The separate View/Widget route checks selector and query version.
            guard isSync(in: state), let time = lastRefresh, time > 0,
                  let profile = execution["profile"]?["id"]?.stringValue,
                  ServiceHost.adapters.contains(where: { adapter in
                      adapter.routes.contains { $0.profile == profile && $0.operation == operation &&
                          $0.action == "refresh" && $0.callers.contains("automation") }
                  }),
                  let saved = try state.components.checkpoint(id), saved.lock == lock,
                  saved.committed != nil else { throw denied }
            if saved.mode == .delta {
                // Only an explicitly displayable, approved provider may share
                // a delta projection. Pre-existing private delta rules stay private.
                let auth = try validate(state)
                guard let live = auth.grant,
                      purposeGrant?.permits(.display, current: live.sources) == true else { throw denied }
            }
            pins += [String(time), saved.queryVersion, saved.selector ?? ""]
        default: throw denied
        }
        return try TaskBasis.fingerprint(pins)
    }

    /// Recheck on every projection and immediately before delivering a cached
    /// page. A nil device denotes metadata-only callers such as context search.
    func visibleResult(in state: ServerState, to reader: UUID?) -> CJ? {
        guard let reader, let result, (try? Policy().page(reader, in: state).workspace) == workspace,
              state.componentsEnabled(area), state.connectionEnabled(for: binding),
              let auth = try? validate(state) else { return nil }
        if let live = auth.grant {
            guard purposeGrant?.permits(.display, current: live.sources) == true else { return nil }
        }
        guard let workspaceResultPin else { return reader == device ? result : nil }
        return (try? resultPin(in: state)) == workspaceResultPin ? result : nil
    }
}
