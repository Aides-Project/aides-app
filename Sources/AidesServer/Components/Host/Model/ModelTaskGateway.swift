import AidesCore
import AidesExecution
import Foundation

/// A destination is selected once, before approval. Credential identity never
/// enters the component-visible request or the model context.
struct ModelTaskDestination: Sendable {
    let model: ModelProfile
    let reviewer: ModelProfile?
    let connection: CloudConnection?
    let credential: UUID?
    let pin: String

    init(_ input: CJ, state: ServerState) throws {
        guard let id = input["model"]?.uuid,
              let profile = state.app.models.first(where:{ $0.id == id }),
              state.app.canUse(profile,interactively:false) else { throw ComponentAdapterError.unavailable }
        guard input["destination"] == .string(profile.kind.isLocal ? "local" : "cloud") else {
            throw ComponentAdapterError.denied
        }
        model = profile
        if profile.kind.isLocal {
            reviewer = nil
            connection = nil
            credential = nil
        } else {
            // The subscription endpoint does not carry max_output_tokens.
            guard let route = state.app.cloudConnection(for:profile), route.method.kind.needsAPIKey,
                  !route.method.isInteractiveOnly else { throw ComponentAdapterError.unavailable }
            connection = route
            credential = try state.keyFiles(for:route).id(for:profile)
            if let id = state.app.settings.reviewModelID {
                guard let selected = state.app.models.first(where: { $0.id == id && $0.supportsLocalReview }) else {
                    throw ComponentAdapterError.unavailable
                }
                reviewer = selected
            } else { reviewer = nil }
        }
        pin = try TaskBasis.fingerprint([TaskBasis.fingerprint(profile),TaskBasis.fingerprint(reviewer),
                                         TaskBasis.fingerprint(connection),TaskBasis.fingerprint(credential)])
    }
}

extension ModelGateway {
    /// One explicit task, one inference. An optional workspace privacy review
    /// has its own bounded local call. No Agent loop, memory, tools or retry.
    func translate(_ plan: TranslationPlan, to target: ModelTaskDestination, request: HostRequest,
                   check: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        let deadline = ContinuousClock.now + .seconds(120)
        return try await withThrowingTaskGroup(of:CJ.self) { tasks in
            tasks.addTask {
                if let reviewer = target.reviewer {
                    let text = try plan.context.reviewableText()
                    let review = LocalReview.context("Translate selected material with " + target.model.kind.rawValue,data:text)
                    let result = try await componentCall(review,limit:128,reviewer:reviewer,to:target,request:request,check:check)
                    guard result.text.utf8.count <= 1024,
                          (try? ComponentJSONDocument.decode(Data(result.text.utf8),path:"review",maxDepth:2))
                            == .object(["allowed":.bool(true)]),
                          (try? LocalReview.validateDecision(result.text)) != nil else { throw ComponentAdapterError.denied }
                }
                let result = try await componentCall(plan.context,limit:plan.spec.limit,reviewer:nil,to:target,request:request,check:check)
                return try plan.result(result)
            }
            tasks.addTask {
                while true {
                    try await Task.sleep(for:.milliseconds(150))
                    guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
                    try await check()
                }
            }
            defer { tasks.cancelAll() }
            guard let answer = try await tasks.next() else { throw ComponentAdapterError.failed }
            try await check()
            return answer
        }
    }

    private func componentCall(_ context: ModelContext, limit: Int, reviewer: ModelProfile?,
                               to target: ModelTaskDestination, request: HostRequest,
                               check: @escaping @Sendable () async throws -> Void) async throws -> ModelOutput {
        let model = reviewer ?? target.model
        try CloudBoundary.validate(context, local: model.kind.isLocal)
        let field = reviewer == nil ? "modelCall" : "modelReview"
        let operation = request.id
        let call = UUID()
        try await check()
        let guarded = client.checkingDispatch {
            // This hook runs *after* provider encoding and local template fitting.
            try CloudBoundary.validate(context, local: model.kind.isLocal)
            try await check()
            try await store.update { state in
                try Task.checkCancellation()
                guard var row = state.components.receipts[operation]?.objectValue,
                      row["status"] == .string("dispatching"), row["modelTask"] != nil,
                      row[field] == nil, row["device"]?.uuid == request.device,
                      try ModelTaskDestination(request.input,state:state).pin == target.pin
                else { throw ComponentAdapterError.denied }
                row[field] = .id(call)
                state.components.receipts[operation] = .object(row)
            }
            try await check()
        }
        let output: ModelOutput
        switch model.kind {
        case .mlx:
            output = try await localModels.withModel(model) { location in
                try await guarded.generate(.init(provider:.mlx,endpoint:location.directory,model:location.modelID,
                    context:context,maxOutputTokens:limit,localModel:location,requiresCompleteOutput:true))
            }
        case .mock:
            output = try await guarded.generate(.init(provider:.stub,endpoint:URL(fileURLWithPath:"/"),
                model:model.model,context:context,maxOutputTokens:limit,requiresCompleteOutput:true))
        default:
            guard reviewer == nil, let connection = target.connection, let key = target.credential,
                  let endpoint = URL(string:connection.method.endpoint) else { throw ComponentAdapterError.denied }
            var inference = ModelRequest(provider:connection.method.executionProvider,endpoint:endpoint,
                model:model.model,apiKey:try host.apiKey(for:key),context:context,maxOutputTokens:limit,
                cloudMethod:connection.method,requiresCompleteOutput:true)
            inference.recordRejectedUsage = { receipt in
                // The component ledger has its own existing counter range.
                // Do not turn an unrepresentable amount into a settled call.
                guard let input = receipt.inputTokens, let generated = receipt.outputTokens,
                      (0...131072).contains(input), (0...131072).contains(generated) else { return }
                try await accountComponentUsage(receipt, operation: operation, field: field, call: call)
            }
            output = try await guarded.generate(inference)
        }
        try await accountComponentUsage(output, operation: operation, field: field, call: call)
        try await check()
        guard (0...limit).contains(output.outputTokens ?? 0) else { throw ComponentAdapterError.limit }
        return output
    }

    private func accountComponentUsage(_ output: ModelOutput, operation: UUID, field: String, call: UUID) async throws {
        // Account even a late response once. Never retain the text in metrics or receipts.
        try await store.update { state in
            guard var row = state.components.receipts[operation]?.objectValue, row[field]?.uuid == call,
                  row[field + "Usage"] == nil else { throw ComponentAdapterError.denied }
            let input = output.inputTokens.flatMap { (0...131072).contains($0) ? $0 : nil }
            let generated = output.outputTokens.flatMap { (0...131072).contains($0) ? $0 : nil }
            guard state.app.metrics.requests < Int.max,
                  state.app.metrics.inputTokens <= Int.max - (input ?? 0),
                  state.app.metrics.outputTokens <= Int.max - (generated ?? 0),
                  state.app.metrics.networkBytes <= Int.max - max(0,output.networkBytes) else {
                throw ComponentAdapterError.limit
            }
            row[field + "Usage"] = .object(["input":input.map(CJ.int) ?? .null,"output":generated.map(CJ.int) ?? .null])
            state.components.receipts[operation] = .object(row)
            state.app.metrics.requests += 1
            state.app.metrics.inputTokens += input ?? 0
            state.app.metrics.outputTokens += generated ?? 0
            state.app.metrics.networkBytes += max(0,output.networkBytes)
            state.revise()
        }
    }
}
