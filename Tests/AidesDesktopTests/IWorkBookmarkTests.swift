import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension FileDeviceSample {
    func work(_ operation: String, _ resource: String = "", generation: UUID? = nil, target: UUID? = nil,
              profile: String = "apple.pages", caller: String = "view", approved: Bool = true,
              input: ComponentJSON = .object([:])) -> AppleInvocation {
        let selection = operation == "selectSource"
        return AppleInvocation(workspace: workspace, origin: origin, host: origin, approver: approved && !selection ? origin : nil,
                               target: target ?? self.target, area: area, project: nil, component: "sample",
                               installation: installation, binding: binding, generation: generation ?? self.generation,
                               resource: resource, profile: profile, operation: operation, input: input, mutation: !selection,
                               authorization: selection, caller: caller)
    }

    func selection(_ actions: [String]) -> AppleSourceRequest {
        .init(invocation: work("selectSource"), actions: actions, expires: Date().addingTimeInterval(60), validate: {})
    }

    func choice(image: Bool = false) throws -> IWorkChoice {
        let doc = root.appending(path: "source.pages")
        try IWorkSample.archive().write(to: doc)
        let jpg = root.appending(path: "image.jpg")
        if image { try IWorkSample.image().write(to: jpg) }
        return IWorkChoice(document: doc, image: image ? jpg : nil, folder: root)
    }
}

@MainActor
struct IWorkBookmarkTests {
    @Test func createOnlyCannotEnumerateTemplatesOrThemesViaCreate() async throws {
        for target in [AutomationTarget.pages, .numbers, .keynote] {
            let field = target == .keynote ? "theme" : "template"
            for actions in [["create"], ["create", "templates"]] {
                let sample = FileDeviceSample()
                try sample.setup()
                defer { sample.cleanup() }
                let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
                let choice = IWorkChoice(document: nil, image: nil, folder: sample.root)
                let grant = try await IWorkBookmark.create(choice, request: sample.sourceRequest(target, actions: actions),
                                                           target: target, access: access)
                for caller in ["view", "agent"] {
                    func create(_ token: String?) -> AppleInvocation {
                        var input: [String: ComponentJSON] = ["name": .string("New." + (target.nativeExtension ?? ""))]
                        if let token { input[field] = .string(token) }
                        return sample.work("create", grant.grant.resource.uuidString, profile: target.profile,
                                           caller: caller, input: .object(input))
                    }
                    #expect(grant.permits(create(nil)))
                    #expect(grant.permits(create("")))
                    #expect(grant.permits(create("1.template")) == actions.contains("templates"))
                    if !actions.contains("templates") {
                        let call = create("1.template")
                        await #expect(throws: AppleFailure.revoked) {
                            _ = try await access.vault.load(call, as: IWorkBookmark.self)
                        }
                    }
                }
            }
        }
    }

    @Test func sameDeviceReopensAndRevocationRemovesOnlyThisGrant() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let choice = try sample.choice(image: true)
        let request = sample.selection(["inspect", "image"])
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let record = try await IWorkBookmark.create(choice, request: request, target: .pages, access: access)
        let handle = record.grant.resource.uuidString
        let afterRestart = sample.vault()
        let copy = try await afterRestart.load(sample.work("inspect", handle), as: IWorkBookmark.self)
        let reopened = try copy.open(source: true, image: true, output: true, protected: [])
        defer { reopened.close() }
        #expect(reopened.document?.path == choice.document?.path)
        #expect(reopened.image?.path == choice.image?.path)
        #expect(reopened.folder?.path == choice.folder?.path)
        #expect(copy.version == record.version)
        #expect(copy.permits(sample.work("image", handle, caller: "agent")))
        for denied in [sample.call("browse", handle), sample.work("image", handle, generation: UUID()),
                       sample.work("image", handle, target: UUID()), sample.work("image", handle, approved: false),
                       sample.work("image", handle, profile: "apple.keynote"), sample.work("open", handle),
                       sample.work("inspect", handle, caller: "widget")] {
            await #expect(throws: AppleFailure.revoked) { try await afterRestart.load(denied, as: IWorkBookmark.self) }
        }
        #expect(throws: AppleFailure.unauthorized) { try copy.validate(reopened, protected: [sample.root.path]) }
        let index = try await afterRestart.index(sample.device)
        try await afterRestart.reconcile(.init(workspaceID: sample.workspace, grants: [copy.grant]),
                                         device: sample.device, snapshot: index)
        let live = try await afterRestart.index(sample.device)
        try await afterRestart.reconcile(.init(workspaceID: sample.workspace, grants: []), device: sample.device, snapshot: live)
        #expect(sample.storage.withLock { $0.isEmpty })
    }

    @Test func sourceAndPicturePinnedBeforeApproval() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let choice = try sample.choice(image: true)
        let request = sample.selection(["inspect", "image"])
        let record = try await IWorkBookmark.create(choice, request: request, target: .pages, access: access)
        try Data("changed".utf8).write(to: #require(choice.image))
        #expect(throws: AppleFailure.conflict) { try record.validate(choice, protected: []) }
        let doc = try #require(choice.document)
        try FileManager.default.moveItem(at: doc, to: sample.root.appending(path: "moved.pages"))
        try IWorkSample.archive().write(to: doc)
        #expect(throws: AppleFailure.revoked) { try record.validate(choice, protected: []) }
        #expect(throws: (any Error).self) { try record.open(source: true, image: false, output: false, protected: []) }
    }

    @Test func noWiderSelectionAndNoReuseOnWorkspaceChange() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let roots = AppleFileRoots(vault: sample.vault()) { _ in throw AppleFailure.invalid }
        let request = sample.selection(["inspect"])
        roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        let access = try roots.iWorkAccess(request.invocation)
        let choice = try sample.choice()
        await #expect(throws: AppleFailure.invalid) {
            try await IWorkBookmark.create(choice, request: request, target: .pages, access: access)
        }
        let source = IWorkChoice(document: choice.document, image: nil, folder: nil)
        roots.stop()
        await #expect(throws: AppleFailure.revoked) {
            try await IWorkBookmark.create(source, request: request, target: .pages, access: access)
        }
        #expect(sample.storage.withLock { $0.isEmpty })
    }
}
