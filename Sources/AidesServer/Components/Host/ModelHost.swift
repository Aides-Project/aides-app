import AidesCore
import AidesExecution
import Foundation

enum ModelHost {
    static func supports(_ op: CJ) -> Bool {
        op["execution"]?["adapter"] == .string("host") && op["execution"]?["capability"] == .string("model")
    }

    static func grant(_ op: CJ, definition: CJ, request: ComponentInvocation, state: ServerState) throws -> String {
        guard request.source.name == "view", request.payload["readOnly"] != .bool(true),
              request.settings["connection"] == nil, supports(op),
              let operations = definition["operations"]?.arrayValue, operations.contains(op),
              operations.allSatisfy(permitsTranslationOperation) else { throw ComponentAdapterError.denied }
        return try ModelTaskDestination(request.input,state:state).pin
    }

    // Check the connector's declarations independently of the user's grants.
    // Apple translation still needs its own source and device lease at dispatch.
    private static func permitsTranslationOperation(_ op: CJ) -> Bool {
        guard let execution = op["execution"], execution["adapter"] == .string("host") else { return false }
        switch execution["capability"]?.stringValue {
        case "model": return execution["profile"]?["id"] == .string("translation")
        case "file", "format": return true
        case "apple": return AppleRoute.resolve(op, caller: "view")?.profile == "apple.translation"
        default: return false
        }
    }

    static func review(_ request: HostRequest) async throws -> String {
        try describe(await prepare(request))
    }

    private static func describe(_ task: Prepared) throws -> String {
        let plan = task.plan
        let route = task.route
        let destination = route.connection?.method.endpoint ?? "Local"
        let review = route.reviewer.map { "\nLocal review · " + $0.model + " · ≤128 tokens" } ?? ""
        let source = task.fileName ?? "Input"
        let selection = plan.units.map { $0.id }.joined(separator:", ")
        let bytes = try plan.context.inputBytes()
        let digest = try TaskBasis.fingerprint(plan.units.map(\.source))
        return """
        Translation · \(plan.language) → \(plan.spec.target) · \(plan.spec.tone)
        \(destination) · \(route.model.model)\(review)
        \(source) · \(selection) · SHA-256 \(digest)
        1 × \(bytes) input bytes · ≤\(plan.spec.limit) output tokens
        \(plan.context.currentMessage.text)
        """
    }

    static func execute(_ request: HostRequest) async throws -> CJ {
        guard let gateway = request.modelGateway else { throw ComponentAdapterError.unavailable }
        let task = try await prepare(request)
        let stamp = try TaskBasis.fingerprint(describe(task))
        guard await request.store.snapshot().components.receipts[request.id]?["modelTask"] == .string(stamp)
        else { throw ComponentAdapterError.conflict }
        do {
            return try await gateway.translate(task.plan,to:task.route,request:request) {
                try await request.check()
                if let handle = task.plan.spec.handle {
                    _ = try await HostFiles.stream(request,handle:handle,limit:0,range:0..<0) { _ in }
                }
            }
        } catch ModelExecutionError.inputLimit { throw ComponentAdapterError.limit }
        catch ModelExecutionError.outputLimit { throw ComponentAdapterError.limit }
        catch ModelExecutionError.unavailable { throw ComponentAdapterError.unavailable }
    }

    private struct Prepared: Sendable {
        let plan: TranslationPlan
        let route: ModelTaskDestination
        let fileName: String?
    }

    private static func prepare(_ request: HostRequest) async throws -> Prepared {
        try await request.check()
        guard request.caller == "view", request.profile == "translation", request.action == "generate",
              request.capability == "model", request.mailBasis == nil else { throw ComponentAdapterError.denied }
        let route = try ModelTaskDestination(request.input,state:await request.store.snapshot())
        let spec = try TranslationSpec(request.input)
        var name: String?
        var result = CJ.null
        if let handle = spec.handle {
            let scope = try await HostFiles.scope(request)
            let file = try await HostFileVault.shared.resolve(handle,scope:scope,action:"read")
            guard file.kind == "external", let executable = Bundle.main.executableURL,
                  (file.name as NSString).pathExtension.lowercased() == (spec.format == "text" ? "txt" : spec.format)
            else { throw ComponentAdapterError.denied }
            name = file.name
            let job = try FormatInvocation(profile:spec.format,action:"inspect",
                input:.object(["handle":.string(handle),"params":try spec.inspectParams()]))
            let directory = executable.resolvingSymlinksInPath().deletingLastPathComponent()
            result = try await FormatCapacity.shared.withSlot {
                let bytes = try await HostFiles.read(request,handle:handle,limit:FormatRegistration.maxBytes)
                return try await job.run([bytes],directory:directory,check:request.check).result
            }
            _ = try await HostFiles.stream(request,handle:handle,limit:0,range:0..<0) { _ in }
        } else if request.selector != nil { throw ComponentAdapterError.denied }
        let plan = try TranslationPlan(spec,result:result,local:route.model.kind.isLocal)
        try await request.check()
        return Prepared(plan:plan,route:route,fileName:name)
    }
}
