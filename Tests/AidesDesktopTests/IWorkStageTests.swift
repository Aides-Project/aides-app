import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension FileDeviceSample {
    func invoke(_ operation: String, _ record: IWorkBookmark, name: String? = nil,
                version: String? = nil) -> AppleServiceRequest {
        var input: [String: ComponentJSON] = [:]
        if let name { input["name"] = .string(name) }
        if let version { input["version"] = .string(version) }
        let invocation = work(operation, record.grant.resource.uuidString, profile: record.grant.profile, input: .object(input))
        return .init(invocation: invocation, expires: Date().addingTimeInterval(60), validate: {})
    }

    func sourceRequest(_ target: AutomationTarget, actions: [String]) -> AppleSourceRequest {
        .init(invocation: work("selectSource", profile: target.profile), actions: actions,
              expires: Date().addingTimeInterval(60), validate: {})
    }
}

@MainActor
struct IWorkStageTests {
    @Test func stagedCopyUsesVerifiedCandidateLeavesOriginalAndIsOneShot() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let choice = try sample.choice(image: true)
        let source = try #require(choice.document)
        let original = try Data(contentsOf: source)
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let record = try await IWorkBookmark.create(choice, request: sample.selection(["inspect", "image"]),
                                                    target: .pages, access: access)
        let inspect = sample.invoke("inspect", record)
        let temporary = try await IWorkFiles.run(inspect, target: .pages, access: access, source: true) { stage in
            #expect(stage.version == record.version)
            #expect(stage.image == nil && stage.output == nil)
            let copy = try #require(stage.document)
            #expect(copy != source)
            #expect(try Data(contentsOf: copy) == original)
            return copy
        }
        #expect(!FileManager.default.fileExists(atPath: temporary.path))
        let new = "副本.pages"
        let candidate = try IWorkSample.archive([("Data/Item.txt", Data("new".utf8))])
        let request = sample.invoke("image", record, name: new, version: record.version)
        let result = try await IWorkFiles.run(request, target: .pages, access: access, source: true, image: true,
                                              version: record.version, name: new) { stage in
            let pins = try AutomationFiles(stage.files, target: .pages)
            let image = try #require(stage.image)
            #expect(try Data(contentsOf: image).starts(with: [137, 80, 78, 71]))
            let output = try #require(stage.output)
            try candidate.write(to: output, options: .withoutOverwriting)
            await #expect(throws: AppleFailure.unauthorized) { try await stage.readOutput() }
            _ = try pins.savedCopy(output, target: .pages)
            #expect(try await stage.readOutput() == candidate)
            try original.write(to: output)
            await #expect(throws: AppleFailure.conflict) { try await stage.publish() }
            try candidate.write(to: output)
            let metadata = try await stage.publish()
            #expect(metadata.state == .local)
            await #expect(throws: AppleFailure.self) { try await stage.publish() }
            return stage
        }
        #expect(try Data(contentsOf: source) == original)
        #expect(try Data(contentsOf: sample.root.appending(path: new)) == candidate)
        await #expect(throws: AppleFailure.revoked) { try await result.check() }
        await #expect(throws: AppleFailure.conflict) {
            try await IWorkFiles.run(request, target: .pages, access: access, source: true, image: true,
                                     version: record.version, name: new) { _ in Issue.record("occupied target") }
        }
    }

    @Test func noStageForPathMismatchExpiredLeaseOrStaleSource() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let choice = try sample.choice()
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let record = try await IWorkBookmark.create(choice, request: sample.selection(["inspect", "savecopy"]),
                                                    target: .pages, access: access)
        for name in ["../Path.pages", ".hidden.pages", "file://elsewhere.pages", "Wrong.docx"] {
            let call = sample.invoke("savecopy", record, name: name, version: record.version)
            await #expect(throws: AppleFailure.self) {
                try await IWorkFiles.run(call, target: .pages, access: access, source: true, version: record.version,
                                         name: name) { _ in Issue.record("invalid target") }
            }
        }
        let inspect = sample.invoke("inspect", record)
        let expired = AppleServiceRequest(invocation: inspect.invocation, expires: .distantPast, validate: {})
        await #expect(throws: AppleFailure.timeout) {
            try await IWorkFiles.run(expired, target: .pages, access: access, source: true) { _ in Issue.record("expired") }
        }
        let locked = AppleServiceRequest(invocation: inspect.invocation, expires: .distantFuture) { throw AppleFailure.locked }
        await #expect(throws: AppleFailure.locked) {
            try await IWorkFiles.run(locked, target: .pages, access: access, source: true) { _ in Issue.record("locked") }
        }
        let stale = sample.invoke("savecopy", record, name: "New.pages", version: "stale")
        await #expect(throws: AppleFailure.conflict) {
            try await IWorkFiles.run(stale, target: .pages, access: access, source: true, version: "stale",
                                     name: "New.pages") { _ in Issue.record("stale version") }
        }
        try Data("edited during approval".utf8).write(to: #require(choice.document))
        await #expect(throws: AppleFailure.conflict) {
            try await IWorkFiles.run(inspect, target: .pages, access: access, source: true) { _ in Issue.record("changed") }
        }
    }

    @Test func selectedRectangleCSVAndNoReplace() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let source = sample.root.appending(path: "Budget.numbers")
        try IWorkSample.archive([("Index/Tables/Tile.iwa", Data([1]))]).write(to: source)
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let choice = IWorkChoice(document: source, image: nil, folder: sample.root)
        let record = try await IWorkBookmark.create(choice,
            request: sample.sourceRequest(.numbers, actions: ["inspect", "export"]), target: .numbers, access: access)
        let data = Data("Year,Total\r\n2026,100".utf8)
        let call = sample.invoke("export", record, name: "Subset.csv", version: record.version)
        try await IWorkFiles.run(call, target: .numbers, access: access, source: true,
                                 version: record.version, name: "Subset.csv") { stage in
            try await stage.writeCSV(data)
            await #expect(throws: AppleFailure.conflict) { try await stage.writeCSV(data) }
            #expect(try await stage.readOutput() == data)
            _ = try await stage.publish()
        }
        #expect(try Data(contentsOf: sample.root.appending(path: "Subset.csv")) == data)
    }

    @Test func keynoteImagesUseOneExclusiveArchive() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let source = sample.root.appending(path: "Presentation.key")
        let deck = try IWorkArchive.store(SyntheticKeynote.members().map { ($0.key, $0.value) })
        try deck.write(to: source)
        let access = try IWorkAccess(vault: sample.vault(), protected: { [] })
        let choice = IWorkChoice(document: source, image: nil, folder: sample.root)
        let record = try await IWorkBookmark.create(choice,
            request: sample.sourceRequest(.keynote, actions: ["inspect", "export"]), target: .keynote, access: access)
        let call = sample.invoke("export", record, name: "Slides.zip", version: record.version)
        let image = try IWorkFormat.png(IWorkSample.image(), suffix: "jpg")
        try await IWorkFiles.run(call, target: .keynote, access: access, source: true,
                                 version: record.version, name: "Slides.zip") { stage in
            let output = try #require(stage.output)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            for name in ["001.png", "002.png"] { try image.write(to: output.appending(path: name)) }
            #expect(try await stage.exportCount() == 2)
            _ = try await stage.publish()
        }
        let export = try IWorkArchive(Data(contentsOf: sample.root.appending(path: "Slides.zip")))
        #expect(Set(export.members.keys) == ["0001.png", "0002.png"])
        #expect(try Data(contentsOf: source) == deck)
    }
}
