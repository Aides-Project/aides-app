import AidesCore
import Foundation
import Testing
@testable import AidesServer

private actor Buffer {
    var bytes = Data()
    var sizes = [Int]()
    func take(_ data: Data) {
        bytes.append(data)
        sizes.append(data.count)
    }
}

struct HostFileVaultTests {
    private let scope = HostFileScope(workspace: UUID(), installation: UUID().uuidString, package: "1:abc",
                                      area: UUID(), epoch: UUID(), binding: UUID(), generation: UUID(), version: 1,
                                      device: UUID(), target: UUID(), resource: "files", caller: "view")
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let bytes = Data(repeating: 77, count: 670_921)

    @Test func chatVerifierCannotExtendOrReplaceAFileLease() async throws {
        let vault = HostFileVault()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "a.bin")
        try bytes.write(to: file)
        let pin = try ComponentFilePin.choose(file, directory: false)
        let selected = HostFile(source: .external(pin), name: "a.bin", size: pin.size, actions: ["read"])
        var agent = scope
        agent.caller = "agent"
        let token = try await vault.issue(selected, scope: agent)
        let verify = try await vault.chatCheck(token, scope: agent, action: "read", leaf: "a.bin")
        try verify()
        await #expect(throws: ComponentAdapterError.denied) {
            _ = try await vault.chatCheck(token, scope: agent, action: "read", leaf: "b.bin")
        }
        await #expect(throws: ComponentAdapterError.denied) {
            _ = try await vault.chatCheck(token, scope: scope, action: "read", leaf: "a.bin")
        }
        await #expect(throws: ComponentAdapterError.denied) {
            _ = try await vault.chatCheck(token, scope: agent, action: "move", leaf: "a.bin")
        }
        await vault.revoke(token)
        #expect(throws: ComponentAdapterError.denied) { try verify() }
        let next = try await vault.issue(selected, scope: agent)
        let check = try await vault.chatCheck(next, scope: agent, action: "read", leaf: "a.bin")
        try check()
        try bytes.write(to: file, options: .atomic)
        #expect(throws: ComponentAdapterError.conflict) { try check() }
    }

    @Test func selectionRejectsLinksAndChangedParents() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appending(path: "folder"), alias = root.appending(path: "alias")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = folder.appending(path: "a.bin")
        try bytes.write(to: source)
        let chosen = try ComponentFilePin.choose(source, directory: false)
        #expect(try chosen.chunk(0..<7) == bytes.prefix(7))
        try fm.createSymbolicLink(at: alias, withDestinationURL: folder)
        #expect(throws: (any Error).self) { try ComponentFilePin.choose(alias.appending(path: "a.bin"), directory: false) }
        try fm.removeItem(at: alias)
        try fm.createSymbolicLink(at: alias, withDestinationURL: source)
        #expect(throws: (any Error).self) { try ComponentFilePin.choose(alias, directory: false) }
        try fm.removeItem(at: alias)
        try fm.linkItem(at: source, to: alias)
        #expect(throws: (any Error).self) { try chosen.chunk(0..<7) }
        try fm.removeItem(at: alias)
        let live = try ComponentFilePin.choose(source, directory: false)
        try fm.moveItem(at: folder, to: alias)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try fm.moveItem(at: alias.appending(path: "a.bin"), to: source)
        #expect(throws: (any Error).self) { try live.chunk(0..<7) }
        for name in ["../a", "a/b", ".hidden", "A.pem", "a\u{202e}f", "a:stream", "A "] {
            #expect(throws: (any Error).self) { try ComponentFilePin.validate(name) }
        }
    }

    @Test func rangeDigestLimitsAndRevocation() async throws {
        let vault = HostFileVault()
        let item = try HostFile.stage(bytes, name: "a.pdf")
        let token = try await vault.issue(item, scope: scope)
        let data = Buffer(), range = 7..<600_000
        let hash = try await vault.stream(token, scope: scope, limit: range.count, range: range, check: { _ in },
                                          consume: { await data.take($0) })
        #expect(hash == ComponentAdapterHost.digest(bytes.subdata(in: range)))
        #expect(await data.bytes == bytes.subdata(in: range))
        #expect(await data.sizes == [262144,262144,75705])
        await #expect(throws: ComponentAdapterError.limit) {
            _ = try await vault.stream(token, scope: scope, limit: 3, check: { _ in }, consume: { _ in })
        }
        await #expect(throws: ComponentAdapterError.invalid) {
            _ = try await vault.stream(token, scope: scope, limit: 3, range: -1..<1, check: { _ in }, consume: { _ in })
        }
        let revoked = Buffer()
        await #expect(throws: ComponentAdapterError.denied) {
            _ = try await vault.stream(token, scope: scope, limit: bytes.count, check: { _ in }, consume: {
                await revoked.take($0)
                await vault.revoke(token)
            })
        }
        #expect(await revoked.sizes == [262144])
    }

    @Test func rejectsChangedScopeOrActionAndExpiry() async throws {
        let vault = HostFileVault(), expired = HostFileVault(ttl: .zero)
        let file = try HostFile.stage(Data(), name: "empty")
        let token = try await vault.issue(file, scope: scope)
        let stale = try await expired.issue(file, scope: scope)
        await #expect(throws: ComponentAdapterError.denied) {
            _ = try await expired.resolve(stale, scope: scope, action: "read")
        }
        await #expect(throws: ComponentAdapterError.denied) {
            _ = try await vault.resolve(token, scope: scope, action: "update")
        }
        var variants = [HostFileScope]()
        for key in [\HostFileScope.workspace, \.area, \.binding, \.generation, \.device, \.target] {
            var other = scope
            other[keyPath: key] = UUID()
            variants.append(other)
        }
        for key in [\HostFileScope.package, \.installation, \.resource, \.caller] {
            var other = scope
            other[keyPath: key] = "other"
            variants.append(other)
        }
        for other in variants {
            await #expect(throws: ComponentAdapterError.denied) {
                _ = try await vault.resolve(token, scope: other, action: "read")
            }
        }
        let digest = try await vault.stream(token, scope: scope, limit: 0, check: { _ in }, consume: { _ in Issue.record() })
        #expect(digest == ComponentAdapterHost.digest(Data()))
    }

    @Test func replacementAndCancellationStopAtBlockBoundary() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appending(path: "a.bin")
        try bytes.write(to: source)
        let pin = try ComponentFilePin.choose(source, directory: false)
        let vault = HostFileVault(), sink = Buffer()
        let token = try await vault.issue(HostFile(source: .external(pin), name: "a.bin", size: pin.size, actions: ["read"]), scope: scope)
        await #expect(throws: ComponentAdapterError.conflict) {
            _ = try await vault.stream(token, scope: scope, limit: bytes.count, check: { _ in }, consume: {
                await sink.take($0)
                try bytes.write(to: source, options: .atomic)
            })
        }
        #expect(await sink.sizes == [262144])
        let second = try await vault.issue(HostFile.stage(bytes, name: "a.bin"), scope: scope)
        let task = Task {
            try await vault.stream(second, scope: scope, limit: bytes.count, check: { _ in }, consume: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }
}
