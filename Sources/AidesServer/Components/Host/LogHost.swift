import AidesCore
import Foundation

enum LogHost {
    static func handles(_ execution: CJ) -> Bool {
        execution["adapter"] == .string("host") && execution["capability"] == .string("file") &&
            execution["profile"]?["id"]?.stringValue?.hasPrefix("logs.") == true
    }

    static func extract(_ execution: CJ) -> Bool {
        handles(execution) && execution["profile"]?["id"] == .string("logs.extract") &&
            execution["action"] == .string("read")
    }

    /// One purpose per operation. A data source must never poll row contents.
    static func permits(_ execution: CJ, caller: String, automatic: Bool) -> Bool {
        switch (execution["profile"]?["id"]?.stringValue, execution["action"]?.stringValue, caller, automatic) {
        case ("logs.list","list","view",true), ("logs.page","read","view",false),
             ("logs.summary","list","widget",true), ("logs.extract","read","agent",false): true
        default: false
        }
    }

    private static func reader(_ request: HostRequest, scope: HostFileScope) throws -> LogReader {
        let grants = try HostFileSelection.grants(request.settings)
        guard grants.count == 1, let source = grants["source"], source.entry == request.binding.entry,
              request.settings["connection"] == nil,
              request.device == scope.device, request.target == scope.target else { throw ComponentAdapterError.denied }
        return try LogReader(scope: scope, grant: source)
    }

    static func execute(_ request: HostRequest, scope: HostFileScope) async throws -> CJ {
        let source = try reader(request, scope: scope)
        try await request.check()
        switch (request.profile, request.action, request.caller) {
        case ("logs.list","list","view"): return try source.list(request.input)
        case ("logs.page","read","view"): return try source.page(request.input)
        case ("logs.summary","list","widget"): return try source.summary(request.input)
        case ("logs.extract","read","agent"):
            let state = await request.store.snapshot()
            guard state.components.receipts[request.id]?["status"] == .string("dispatching"),
                  request.mailBasis?.selectedConnectors?.contains(request.binding.id) == true,
                  request.localModel == true else { throw ComponentAdapterError.denied }
            return try source.excerpt(request.input)
        default: throw ComponentAdapterError.denied
        }
    }

    static func review(_ request: HostRequest) async throws -> String {
        guard request.caller == "agent", request.localModel == true, let basis = request.mailBasis,
              basis.selectedConnectors?.contains(request.binding.id) == true else { throw ComponentAdapterError.denied }
        let scope = try await HostFiles.scope(request)
        let source = try reader(request, scope: scope)
        let row = try source.excerpt(request.input)
        try await request.check()
        guard let number = row["line"]?.intValue, let text = row["message"]?.stringValue else {
            throw ComponentAdapterError.invalid
        }
        return "One redacted log line → Local · \(basis.target.identifier)\nLine \(number) · \(text)"
    }
}
