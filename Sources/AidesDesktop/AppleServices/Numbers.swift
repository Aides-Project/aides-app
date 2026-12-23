import AidesCore
import Foundation

@MainActor
struct AppleNumbersAdapter: AppleServiceAdapter {
    let profile = AutomationTarget.numbers.profile

    func status() async -> AppleServiceStatus { await AppleAutomation.status(.numbers) }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        let call = request.invocation
        guard call.profile == profile, call.authorization, call.operation == "selectSource",
              !call.mutation, call.caller == "view", call.resource.isEmpty,
              !request.actions.isEmpty, request.actions.allSatisfy({
                  AppleRoute.resolve(profile: profile, operation: $0) != nil
              }) else { throw AppleFailure.unauthorized }
        try await request.check()
        let status = try await AppleAutomation.authorize(.numbers)
        try await request.check()
        guard status.access == .authorized, request.actions.allSatisfy(status.operations.contains) else {
            throw AppleFailure.unsupported
        }
        let selection = try await IWorkFiles.select(request, target: .numbers)
        try await request.check()
        return selection
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        guard call.profile == profile, !call.authorization, call.mutation, call.approver != nil,
              let route = AppleRoute.resolve(profile: profile, operation: call.operation),
              route.callers.contains(call.caller), route.accepts(input: call.input) else { throw AppleFailure.unauthorized }
        try await request.check()
        return try await Self.perform(request)
    }

    @concurrent private static func perform(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        let plan = try NumbersPlan(operation: call.operation, input: call.input)
        if case let .templates(offset) = plan.action {
            let access = try await AppleFileRoots.shared.iWorkAccess(call)
            let check: @Sendable () async throws -> Void = {
                try await request.check()
                _ = try await access.protected()
                _ = try await access.vault.load(call, as: IWorkBookmark.self)
            }
            try await check()
            return try await AppleAutomation.perform(.numbers, operation: call.operation, check: check) {
                try NumbersTransaction.templates($0, offset: offset, generation: call.generation)
            }
        }
        return try await IWorkFiles.withFiles(request, target: .numbers, source: call.operation != "create",
                                             version: plan.version, name: plan.name) { stage in
            let operation = try await AppleAutomation.perform(.numbers, operation: call.operation, files: stage.files,
                                                             check: { try await stage.check() }) { ae in
                try NumbersTransaction.run(plan, ae: ae, source: stage.document, output: stage.output,
                                           version: stage.version, generation: call.generation)
            }
            try await stage.check()
            var result = operation.result
            if let name = plan.name {
                if let csv = operation.csv { try await stage.writeCSV(csv) }
                let data = try await stage.readOutput()
                switch plan.action {
                case .csv:
                    guard data == operation.csv else { throw AppleFailure.conflict }
                case let .export(format):
                    guard let sample = operation.sample else { throw AppleFailure.conflict }
                    try sample.verify(data, as: format)
                default: break // native output is pinned to the exact reopened document
                }
                try await stage.check()
                _ = try await stage.publish()
                result["name"] = .string(name)
                result["verified"] = .bool(true)
            }
            return .object(result)
        }
    }
}
