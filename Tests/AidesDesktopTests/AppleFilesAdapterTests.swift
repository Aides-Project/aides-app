import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AppleFilesAdapterTests {
    typealias Value = ComponentJSON

    func install(_ sample: FileDeviceSample, url: URL? = nil) async throws -> (AppleFilesAdapter, String) {
        let roots = AppleFileRoots(vault: sample.vault()) { _ in .init(url: url ?? sample.root, syncFolder: false) }
        roots.start(workspace: sample.workspace, device: sample.target, protected: { [] })
        let adapter = AppleFilesAdapter(roots: roots, presentation: nil)
        let status = await adapter.status()
        let selection = try await adapter.selectSource(sample.request(actions: status.operations))
        return (adapter, selection.resourceID)
    }

    func invoke(_ sample: FileDeviceSample, _ installed: (AppleFilesAdapter, String),
                _ name: String, _ input: Value) async throws -> Value {
        let invocation = sample.call(name, installed.1, input: input)
        return try await installed.0.execute(.init(invocation: invocation, expires: Date().addingTimeInterval(60),
                                                   validate: {}))
    }

    func listing(folder: String = "", limit: Int = 100, offset: Int = 0, query: String = "") -> Value {
        .object(["folder": .string(folder), "query": .string(query),
                 "offset": .number(Double(offset)), "limit": .number(Double(limit))])
    }

    func reference(_ row: Value) throws -> Value {
        .object(["id": try #require(row["id"]), "version": try #require(row["version"])])
    }

    @Test func browseDerivesOpaqueIDsAndHonorsFolderBoundaries() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let sub = sample.root.appending(path: "Budget")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try Data("parent".utf8).write(to: sample.root.appending(path: "Report.txt"))
        try Data("child".utf8).write(to: sub.appending(path: "Report.txt"))
        try Data("private".utf8).write(to: sub.appending(path: "credentials"))
        try FileManager.default.createSymbolicLink(at: sub.appending(path: "Alias"), withDestinationURL: sample.root)
        let adapter = try await install(sample)
        let first = try await invoke(sample, adapter, "browse", listing(limit: 1))
        #expect(first["more"] == .bool(true))
        #expect(first["offset"] == .number(1))
        let next = try await invoke(sample, adapter, "browse", listing(limit: 1, offset: 1))
        #expect(next["more"] == .bool(false))
        let row = try #require(first["items"]?.arrayValue?.first)
        let folder = try #require(row["id"]?.stringValue)
        #expect(UUID(uuidString: folder) != nil)
        let partial = try await invoke(sample, adapter, "browse", listing(folder: folder))
        #expect(partial["status"] == .string("partial"))
        #expect(partial["items"]?.arrayValue?.count == 1)
        let child = try await invoke(sample, adapter, "browse", listing(folder: folder, query: "report"))
        let report = try #require(child["items"]?.arrayValue?.first)
        #expect(report["name"] == .string("Report.txt"))
        #expect(report["size"] == .number(5))
        let data = try JSONEncoder().encode(child)
        #expect(!String(decoding: data, as: UTF8.self).contains(sample.root.path))
        let ref = try reference(report)
        let details = try await invoke(sample, adapter, "details", ref)
        #expect(details == report)
        let loaded = try await invoke(sample, adapter, "download", ref)
        #expect(loaded["status"] == .string("local"))
        let other = try await install(sample)
        await #expect(throws: AppleFailure.revoked) { try await invoke(sample, other, "details", ref) }
        await #expect(throws: AppleFailure.revoked) { try await invoke(sample, adapter, "browse", listing(folder: "..")) }
        await #expect(throws: AppleFailure.conflict) { try await invoke(sample, adapter, "browse", listing(offset: 3)) }
        await #expect(throws: AppleFailure.invalid) { try await invoke(sample, adapter, "browse", listing(limit: 101)) }
        try Data("edited".utf8).write(to: sub.appending(path: "Report.txt"))
        await #expect(throws: AppleFailure.conflict) { try await invoke(sample, adapter, "details", ref) }
        adapter.0.disconnect()
        await #expect(throws: AppleFailure.revoked) { try await invoke(sample, adapter, "details", ref) }
    }

    @Test func selectedFileNeverExposesSiblings() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let file = sample.root.appending(path: "one.txt")
        try Data("one".utf8).write(to: file)
        try Data("other".utf8).write(to: sample.root.appending(path: "two.txt"))
        let adapter = try await install(sample, url: file)
        let output = try await invoke(sample, adapter, "browse", listing())
        let rows = try #require(output["items"]?.arrayValue)
        #expect(rows.count == 1)
        #expect(rows.first?["name"] == .string("one.txt"))
        let none = try await invoke(sample, adapter, "browse", listing(query: "two"))
        #expect(none["status"] == .string("empty"))
        let invalid: Value = .object(["id": .string(""), "version": .string(""), "path": .string("other")])
        await #expect(throws: AppleFailure.invalid) { try await invoke(sample, adapter, "details", invalid) }
    }

    @Test func approvedTransfersCheckContentsAndNeverReplaceFiles() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let file = sample.root.appending(path: "one.txt")
        let data = Data("Example".utf8)
        try data.write(to: file)
        let adapter = try await install(sample)
        let output = try await invoke(sample, adapter, "browse", listing())
        let row = try #require(output["items"]?.arrayValue?.first)
        let ref = try reference(row)
        let bytes = try await invoke(sample, adapter, "read", ref)
        #expect(bytes["bytes"] == .string(data.base64EncodedString()))
        let details = try await invoke(sample, adapter, "details", .object(["id": .string(""), "version": .string("")]))
        var copy: [String: Value] = ["folder": .string(""), "name": .string("copy.txt"),
                                     "bytes": try #require(bytes["bytes"]), "digest": .string("bad"),
                                     "version": try #require(details["version"])]
        let invalid = Value.object(copy)
        await #expect(throws: AppleFailure.invalid) { try await invoke(sample, adapter, "create", invalid) }
        copy["digest"] = bytes["digest"]
        let receipt = try await invoke(sample, adapter, "create", .object(copy))
        #expect(receipt["digest"] == bytes["digest"])
        #expect(receipt["status"] == .string("local"))
        #expect(try Data(contentsOf: sample.root.appending(path: "copy.txt")) == data)
        #expect(try Data(contentsOf: file) == data)
        let replay = Value.object(copy)
        await #expect(throws: AppleFailure.conflict) { try await invoke(sample, adapter, "create", replay) }
        let noApproval = AppleInvocation(workspace: sample.workspace, origin: sample.origin, host: sample.origin,
            approver: nil, target: sample.target, area: sample.area, project: nil, component: "sample",
            installation: sample.installation, binding: sample.binding, generation: sample.generation,
            resource: adapter.1, profile: "apple.files", operation: "read", input: ref, mutation: false)
        await #expect(throws: AppleFailure.invalid) {
            try await adapter.0.execute(.init(invocation: noApproval, expires: .distantFuture, validate: {}))
        }
    }

    @Test func twoTargetsWithSameFolderAndFilenamesShareNoCapabilities() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let peer = UUID()
        let localFile = sample.root.appending(path: "Studio/Reports")
        let remoteFile = sample.root.appending(path: "Laptop/Reports")
        for folder in [localFile, remoteFile] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(folder == localFile ? "A".utf8 : "BBB".utf8).write(to: folder.appending(path: "Same.txt"))
        }
        let first = try await install(sample, url: localFile)
        let local = try await invoke(sample, first, "browse", listing())
        let localRow = try #require(local["items"]?.arrayValue?.first)
        let peerRoots = AppleFileRoots(vault: sample.vault()) { _ in .init(url: remoteFile, syncFolder: false) }
        peerRoots.start(workspace: sample.workspace, device: peer, protected: { [] })
        let adapter = AppleFilesAdapter(roots: peerRoots, presentation: nil)
        let peerChoice = try await adapter.selectSource(.init(invocation: sample.call("selectSource", target: peer),
            actions: ["browse", "details"], expires: Date().addingTimeInterval(60), validate: {}))
        let call = sample.call("browse", peerChoice.resourceID, input: listing(), target: peer)
        let output = try await adapter.execute(.init(invocation: call, expires: .distantFuture, validate: {}))
        let peerRow = try #require(output["items"]?.arrayValue?.first)
        #expect(localRow["name"] == peerRow["name"])
        #expect(localRow["id"] != peerRow["id"])
        #expect(localRow["size"] == .number(1))
        #expect(peerRow["size"] == .number(3))
        let forged = sample.call("details", peerChoice.resourceID, input: try reference(localRow), target: peer)
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.execute(.init(invocation: forged, expires: .distantFuture, validate: {}))
        }
        let crossed = sample.call("browse", first.1, input: listing(), target: peer)
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.execute(.init(invocation: crossed, expires: .distantFuture, validate: {}))
        }
    }

    @Test func rejectsUnavailableAndUnapprovedContentBeforeSideEffects() async throws {
        let sample = FileDeviceSample()
        try sample.setup()
        defer { sample.cleanup() }
        let file = sample.root.appending(path: "large.bin")
        try Data(count: (192 << 10) + 1).write(to: file)
        let adapter = try await install(sample)
        let list = try await invoke(sample, adapter, "browse", listing())
        let row = try #require(list["items"]?.arrayValue?.first)
        let ref = try reference(row)
        await #expect(throws: AppleFailure.tooLarge) { try await invoke(sample, adapter, "read", ref) }
        let read = sample.call("read", adapter.1, input: ref)
        await #expect(throws: AppleFailure.offline) {
            try await adapter.0.execute(.init(invocation: read, expires: .distantFuture) { throw AppleFailure.offline })
        }
        let metadataOnly = try await adapter.0.selectSource(sample.request(actions: ["browse"]))
        let ungranted = sample.call("read", metadataOnly.resourceID, input: ref)
        await #expect(throws: AppleFailure.revoked) {
            try await adapter.0.execute(.init(invocation: ungranted, expires: .distantFuture, validate: {}))
        }
        let open = sample.call("open", adapter.1, input: ref)
        await #expect(throws: AppleFailure.invalid) {
            try await adapter.0.execute(.init(invocation: open, expires: .distantFuture, validate: {}))
        }
    }
}
