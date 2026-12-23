import AidesCore
import Foundation

@MainActor
struct ApplePagesAdapter: AppleServiceAdapter {
    let profile = AutomationTarget.pages.profile

    func status() async -> AppleServiceStatus { await AppleAutomation.status(.pages) }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        try await request.check()
        guard call.authorization, call.operation == "selectSource", call.profile == profile,
              call.resource.isEmpty, call.caller == "view", !call.mutation, !request.actions.isEmpty,
              request.actions.allSatisfy({ AppleRoute.resolve(profile: profile, operation: $0) != nil }),
              // Source operations require a prior, explicit version inspection.
              request.actions.contains("inspect") || request.actions.allSatisfy({ ["create", "templates"].contains($0) })
        else { throw AppleFailure.unauthorized }
        let authorized = try await AppleAutomation.authorize(.pages, request: request)
        try await request.check()
        guard authorized.access == .authorized, Set(authorized.operations).isSuperset(of: request.actions)
        else { throw AppleFailure.unsupported }
        let selection = try await IWorkFiles.select(request, target: .pages)
        try await request.check()
        return selection
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        try await request.check()
        let call = request.invocation
        guard call.profile == profile, !call.authorization, call.mutation, call.approver != nil,
              !call.resource.isEmpty, let route = AppleRoute.resolve(profile: profile, operation: call.operation),
              route.callers.contains(call.caller), route.requiresApproval, route.accepts(input: call.input)
        else { throw AppleFailure.unauthorized }
        let plan = try PagesPlan(operation: call.operation, input: call.input)
        if case .templates(let offset) = plan.action {
            let check = try await IWorkAccess.grantCheck(request)
            return try await AppleAutomation.perform(.pages, operation: plan.operation, check: check) {
                try PagesTemplates(ae: $0, generation: call.generation).list(offset: offset)
            }
        }
        return try await Self.run(plan, request: request)
    }

    private nonisolated static func run(_ plan: PagesPlan, request: AppleServiceRequest) async throws -> ComponentJSON {
        if case let .style(_, _, font, _) = plan.action { try PagesDocument.checkFont(font) }
        return try await IWorkFiles.withFiles(request, target: .pages, source: plan.requiresSource,
                                              image: plan.operation == "image", version: plan.version, name: plan.name) { stage in
            try await stage.check()
            let transaction = PagesTransaction(plan: plan, generation: request.invocation.generation,
                                               version: stage.version, document: stage.document,
                                               image: stage.image, output: stage.output)
            let result = try await AppleAutomation.perform(.pages, operation: plan.operation, files: stage.files,
                                                           check: { try await stage.check() }) { ae in
                try transaction.perform(ae)
            }
            try await stage.check()
            guard let name = plan.name else { return result.value }
            guard var receipt = result.value.objectValue else { throw AppleFailure.invalid }
            if let export = result.export { try export.verify(await stage.readOutput()) }
            try await stage.check()
            let saved = try await stage.publish()
            receipt["name"] = .string(name)
            receipt["state"] = .string(saved.state.rawValue)
            receipt["status"] = .string("verified")
            return .object(receipt)
        }
    }
}
