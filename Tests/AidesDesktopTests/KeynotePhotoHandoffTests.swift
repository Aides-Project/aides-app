import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct KeynotePhotoHandoffTests {
    /// Exercise the two independent grants in one workspace on one device.
    /// The chooser and event transport are synthetic. File, bookmark, image
    /// and archive processing use the production implementations.
    @Test func onlyTheExplicitPhotoCopyReachesTheApprovedSlide() async throws {
        let fake = FakePhotos(), photos = fake.adapter
        try fake.files.setup()
        defer { photos.disconnect(); fake.roots.stop(); fake.files.cleanup() }
        let root = fake.files.root
        let other = root.appending(path: "Other.jpg")
        let unrelated = try IWorkSample.image()
        try unrelated.write(to: other)
        let resource = try await photos.selectSource(fake.sample.select(["pick", "export"])).resourceID
        let previous = try await photos.execute(fake.pick(resource))
        let selected = try await photos.execute(fake.pick(resource))
        let name: [String: ComponentJSON] = ["name": .string("Selected.jpg")]
        let stale = fake.request("export", resource, try fake.ref(previous, name))
        await #expect(throws: AppleFailure.conflict) { try await photos.execute(stale) }
        let save = fake.request("export", resource, try fake.ref(selected, name))
        #expect(try await photos.execute(save)["status"] == .string("verified"))
        #expect(fake.albumReads == 0 && fake.prompts.isEmpty)
        let jpeg = root.appending(path: "Selected.jpg")
        let copy = try Data(contentsOf: jpeg)
        #expect(try copy == PhotosImage(fake.sample.still()).jpeg)
        let pixels = try IWorkFormat.png(copy, suffix: "jpg")
        #expect(try pixels != IWorkFormat.png(unrelated, suffix: "jpg"))
        #expect(pixels.range(of: Data("Private Artist".utf8)) == nil)

        let deck = root.appending(path: "Silent.key")
        let original = try IWorkArchive.store(SyntheticKeynote.members().map { ($0.key, $0.value) })
        try original.write(to: deck)
        let sample = fake.sample
        let installation = UUID(), generation = UUID(), binding = UUID()
        func call(_ op: String, _ handle: String, _ fields: [String: ComponentJSON] = [:]) -> AppleInvocation {
            let selection = op == "selectSource"
            return .init(workspace: sample.workspace, origin: sample.origin, host: nil,
                         approver: selection ? nil : sample.device, target: sample.device, area: sample.area,
                         project: nil, component: "presentations", installation: installation, binding: binding,
                         generation: generation, resource: handle, profile: "apple.keynote", operation: op,
                         input: .object(fields), mutation: !selection, authorization: selection, caller: "view")
        }
        let actions = ["inspect", "image"]
        let source = AppleSourceRequest(invocation: call("selectSource", "", ["actions": .array(actions.map(ComponentJSON.string))]),
                                        actions: actions, expires: Date().addingTimeInterval(60), validate: {})
        let access = try fake.roots.iWorkAccess(source.invocation)
        let borrowed = call("inspect", resource)
        await #expect(throws: AppleFailure.revoked) { try await access.vault.load(borrowed, as: IWorkBookmark.self) }
        let photoGrant = try await access.vault.load(save.invocation, as: PhotosGrant.self)
        try await access.vault.discard(photoGrant.grant, device: photoGrant.device)
        await #expect(throws: AppleFailure.revoked) { try await photos.execute(save) }
        let withoutImage = try await IWorkBookmark.create(.init(document: deck, image: nil, folder: root),
            request: source, target: .keynote, access: access)
        #expect(throws: AppleFailure.unauthorized) {
            try withoutImage.open(source: true, image: true, output: true, protected: [])
        }
        try await access.vault.discard(withoutImage.grant, device: withoutImage.device)
        let grant = try await IWorkBookmark.create(.init(document: deck, image: jpeg, folder: root),
            request: source, target: .keynote, access: access)
        let handle = grant.grant.resource.uuidString
        let inspect = AppleServiceRequest(invocation: call("inspect", handle), expires: source.expires, validate: {})
        let preview = try await IWorkFiles.run(inspect, target: .keynote, access: access, source: true) { stage in
            #expect(stage.image == nil)
            return try await Self.run(inspect.invocation, stage: stage, pixels: pixels)
        }
        let version = try #require(preview["version"]?.stringValue)
        let filename = "Result.key"
        let image = call("image", handle, ["name": .string(filename), "version": .string(version), "slide": .number(1),
            "x": .number(12), "y": .number(16), "width": .number(90), "height": .number(50)])
        let request = AppleServiceRequest(invocation: image, expires: source.expires, validate: {})
        let result = try await IWorkFiles.run(request, target: .keynote, access: access, source: true,
            image: true, version: version, name: filename) { stage in
            try await Self.run(image, stage: stage, pixels: pixels)
        }
        #expect(result["status"] == .string("verified"))
        let output = try Data(contentsOf: root.appending(path: filename))
        let embedded = try IWorkArchive(output).members.filter { $0.key.hasPrefix("Data/") }
        #expect(embedded == ["Data/Selected.png": pixels])
        #expect(try Data(contentsOf: deck) == original)
        #expect(try Data(contentsOf: jpeg) == copy)
        #expect(try Data(contentsOf: other) == unrelated)
        try await access.vault.discard(grant.grant, device: grant.device)
        await #expect(throws: AppleFailure.revoked) {
            try await IWorkFiles.run(request, target: .keynote, access: access, source: true,
                image: true, version: version, name: filename) { _ in Issue.record("revoked image reached Keynote") }
        }
    }

    private nonisolated static func run(_ call: AppleInvocation, stage: IWorkStage, pixels: Data) async throws -> ComponentJSON {
        typealias D = AutomationDescriptor
        let peer = try KeynotePeer()
        let plan = try KeynotePlan(call)
        var inserted = false
        let session = try AutomationSession(target: .keynote, operation: call.operation, files: stage.files,
            notes: nil, terms: ["KnSd", "KnMs", "imag", "NmTb", "shct"], preflight: { _ in }) { op, args in
            switch op {
            case .make:
                #expect(!inserted)
                #expect(args["kocl"]?.typeCodeValue == automationCode("imag"))
                let url = try #require(args["prdt"]?.forKeyword(automationCode("file"))?.fileURLValue)
                #expect(url == stage.image)
                #expect(try Data(contentsOf: url) == pixels)
                inserted = true
                return try D.aeReference(peer.document.child(.slide, .index(1)).child(.image, .index(1)))
            case .count where args["kocl"]?.typeCodeValue == automationCode("imag"):
                return D(int32: inserted ? 1 : 0)
            case .get where inserted:
                switch args["----"]?.forKeyword(automationCode("seld"))?.typeCodeValue {
                case automationCode("sipo"): return D.aeList([D(int32: 12), D(int32: 16)])
                case automationCode("sitw"): return D(int32: 90)
                case automationCode("sith"): return D(int32: 50)
                default: break
                }
            case .save:
                let output = try #require(stage.output)
                var data = SyntheticKeynote.members()
                data["Data/Selected.png"] = try Data(contentsOf: #require(stage.image))
                try IWorkArchive.store(data.map { ($0.key, $0.value) }).write(to: output, options: .withoutOverwriting)
                peer.path = output
                return .null()
            default: break
            }
            return try peer.send(op, args)
        }
        let outcome = try session.run { ae in
            try KeynoteOutcome.perform(plan, generation: call.generation, stage: stage, ae: ae)
        }
        #expect(inserted == plan.needsImage)
        #expect(peer.path == nil && peer.noteReads == 0)
        return try await outcome.finish(plan, stage: stage)
    }
}
