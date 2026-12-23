import AidesCore
import Foundation

@MainActor
final class AppleKeynoteAdapter: AppleServiceAdapter {
    let profile = AutomationTarget.keynote.profile
    private var show: KeynoteShowScope?
    private var epoch = UUID()

    func status() async -> AppleServiceStatus { await AppleAutomation.status(.keynote) }

    func disconnect() {
        epoch = UUID()
        if let show { AppleAutomation.forgetPresentation(binding: show.generation) }
        show = nil
    }

    func selectSource(_ request: AppleSourceRequest) async throws -> AppleSourceSelection {
        try await request.check()
        let call = request.invocation, actions = Set(request.actions)
        guard call.authorization, !call.mutation, call.caller == "view", call.operation == "selectSource",
              call.profile == profile, call.resource.isEmpty, !actions.isEmpty,
              actions.allSatisfy({ AppleRoute.resolve(profile: profile, operation: $0) != nil }),
              actions.isSubset(of: ["templates", "create"]) || actions.contains("inspect"),
              actions.isDisjoint(with: ["next", "previous", "stop"]) || actions.contains("present")
        else { throw AppleFailure.unauthorized }
        let authorization = try await AppleAutomation.authorize(.keynote)
        try await request.check()
        guard authorization.access == .authorized, actions.isSubset(of: authorization.operations)
        else { throw AppleFailure.unsupported }
        let selection = try await IWorkFiles.select(request, target: .keynote)
        try await request.check()
        return selection
    }

    func execute(_ request: AppleServiceRequest) async throws -> ComponentJSON {
        try await request.check()
        let call = request.invocation
        let plan = try KeynotePlan(call)
        let session = epoch
        switch plan.action {
        case .themes(let offset):
            return try await AppleAutomation.perform(.keynote, operation: call.operation,
                check: { try await Self.checkGrant(request) }) { ae in
                try KeynoteDocument.themes(ae, generation: call.generation, offset: offset)
            }
        case .control(let command):
            guard show == KeynoteShowScope(call) else { throw AppleFailure.conflict }
            do {
                let receipt = try await AppleAutomation.perform(.keynote, operation: call.operation,
                    binding: call.generation, check: { try await Self.checkGrant(request) }) { ae in
                    try KeynoteDocument.control(ae, command)
                }
                guard session == epoch else { throw AppleFailure.unknown }
                if receipt["status"] == .string("stopped") { show = nil }
                return receipt
            } catch {
                if session == epoch { disconnect() }
                throw error
            }
        case .present:
            let result = try await Self.run(plan, request: request)
            guard epoch == session else {
                AppleAutomation.forgetPresentation(binding: call.generation)
                throw AppleFailure.unknown
            }
            show = KeynoteShowScope(call)
            return result
        default:
            return try await Self.run(plan, request: request)
        }
    }

    // Templates and interactive controls need no staging directory, but
    // still require the same device-side capability on every lease refresh.
    private nonisolated static func checkGrant(_ request: AppleServiceRequest) async throws {
        try await request.check()
        let access = try await AppleFileRoots.shared.iWorkAccess(request.invocation)
        do { _ = try await access.vault.load(request.invocation, as: IWorkBookmark.self) }
        catch { throw AppleFailure.revoked }
        _ = try await access.protected()
        try await request.check()
    }

    private nonisolated static func run(_ plan: KeynotePlan, request: AppleServiceRequest) async throws -> ComponentJSON {
        let call = request.invocation
        return try await IWorkFiles.withFiles(request, target: .keynote, source: plan.needsSource, image: plan.needsImage,
                                              version: plan.version, name: plan.name) { stage in
            try await stage.check()
            let outcome = try await AppleAutomation.perform(.keynote, operation: call.operation, files: stage.files,
                                                             binding: call.generation, check: { try await stage.check() }) { ae in
                try KeynoteOutcome.perform(plan, generation: call.generation, stage: stage, ae: ae)
            }
            try await stage.check()
            return try await outcome.finish(plan, stage: stage)
        }
    }
}

struct KeynoteShowScope: Equatable {
    let workspace, area, installation, binding, generation, target: UUID
    let project: UUID?
    let resource: String

    init(_ call: AppleInvocation) {
        workspace = call.workspace
        area = call.area
        project = call.project
        installation = call.installation
        binding = call.binding
        generation = call.generation
        target = call.target
        resource = call.resource
    }
}

enum KeynoteOutcome: Sendable {
    case result(ComponentJSON)
    case save(Int)
    case export(KeynoteExport)

    static func perform(_ plan: KeynotePlan, generation: UUID, stage: IWorkStage, ae: AutomationSession) throws -> Self {
        guard try !ae.get(.playing, of: .application).bool() else { throw AppleFailure.busy }
        let document: AEObject
        if case .edit(.create(let theme, _)) = plan.action {
            document = try KeynoteDocument.create(ae, theme: theme, generation: generation)
        } else {
            guard let source = stage.document else { throw AppleFailure.unauthorized }
            document = try ae.open(source)
        }
        let deck = try KeynoteDocument(ae, document)
        switch plan.action {
        case .inspect(let index, let notes):
            return try .result(deck.inspect(index, notes: notes, version: stage.version))
        case .open:
            try ae.confirm(try ae.count(.slide, of: document) == deck.count)
            return .result(.object(["status": .string("opened"), "slides": .number(Double(deck.count))]))
        case .present(let index): return try .result(deck.present(index))
        case .edit(let change):
            guard let output = stage.output else { throw AppleFailure.unauthorized }
            return try .save(deck.save(change, image: stage.image, output: output))
        case .export(let format):
            guard let output = stage.output else { throw AppleFailure.unauthorized }
            return try .export(KeynoteExport.write(deck, to: output, as: format))
        default: throw AppleFailure.invalid
        }
    }

    func finish(_ plan: KeynotePlan, stage: IWorkStage) async throws -> ComponentJSON {
        let slides: Int
        switch self {
        case .result(let result): return result
        case .save(let count):
            _ = try await stage.readOutput()
            slides = count
        case .export(let proof):
            slides = proof.pages.count
            switch plan.action {
            case .export(.images):
                guard try await stage.exportCount() == slides else { throw AppleFailure.invalid }
            case .export(.pdf): try await proof.verifyPDF(stage.readOutput())
            case .export(.powerPoint): try await proof.verifyPowerPoint(stage.readOutput())
            default: throw AppleFailure.invalid
            }
        }
        guard let name = plan.name else { throw AppleFailure.invalid }
        try await stage.check()
        let saved = try await stage.publish()
        return .object(["status": .string("verified"), "name": .string(name),
                        "state": .string(saved.state.rawValue), "slides": .number(Double(slides))])
    }
}
