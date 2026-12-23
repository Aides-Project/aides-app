import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ShortcutCLITests {
    @Test func fixedArgumentsNeverContainWorkflowNameOrInputText() throws {
        let id = UUID()
        #expect(ShortcutCLI.Command.list.arguments == ["list", "--show-identifiers"])
        #expect(ShortcutCLI.Command.run(id, nil, .text).arguments ==
                ["run", id.uuidString, "--output-type", "public.utf8-plain-text"])
        #expect(ShortcutCLI.Command.run(id, nil, .none).arguments == ["run", id.uuidString])
        #expect(ShortcutCLI.Command.run(id, nil, .none).budget == nil)
    }

    @Test func fileModeStagesOnlyABoundedRegularCopy() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let source = root.appendingPathComponent("--test 说明.txt")
        let data = Data("synthetic 🧪".utf8)
        try data.write(to: source)
        let copy = try ShortcutFileCopy(ShortcutFileCopy.pin(source))
        defer { copy.remove() }
        let args = ShortcutCLI.Command.run(UUID(), copy, .none).arguments
        #expect(args.suffix(2) == ["--input-path", copy.url.path])
        #expect(!args.joined().contains(source.lastPathComponent))
        #expect(try Data(contentsOf: copy.url) == data)
        #expect(try manager.attributesOfItem(atPath: copy.url.path)[.posixPermissions] as? Int == 0o600)
        copy.remove()
        #expect(!manager.fileExists(atPath: copy.url.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: source) == data)
        let symlink = root.appendingPathComponent("link.txt")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: source)
        #expect(throws: (any Error).self) { try ShortcutFileCopy(ShortcutFileCopy.pin(symlink)) }
        for name in ["credential.key", ".env.production.txt", "image.jpg", "file"] {
            let url = root.appendingPathComponent(name)
            try data.write(to: url)
            #expect(throws: (any Error).self) { try ShortcutFileCopy(ShortcutFileCopy.pin(url)) }
        }
        let stale = try ShortcutFileCopy.pin(source)
        try Data([0, 1, 2, 3]).write(to: source)
        #expect(throws: AppleFailure.conflict) { try ShortcutFileCopy(stale) }
        #expect(throws: AppleFailure.invalid) { try ShortcutFileCopy(ShortcutFileCopy.pin(source)) }
        try Data(count: ShortcutScope.fileLimit + 1).write(to: source)
        #expect(throws: AppleFailure.tooLarge) { try ShortcutFileCopy(ShortcutFileCopy.pin(source)) }
        try data.write(to: source)
        try manager.linkItem(at: source, to: root.appendingPathComponent("alias.txt"))
        #expect(throws: AppleFailure.unauthorized) { try ShortcutFileCopy(ShortcutFileCopy.pin(source)) }
    }

    @Test func fileSelectedBeforeLeaseRenewalCannotBeReplacedWhileWaiting() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let url = root.appendingPathComponent("review.txt")
        try Data("chosen".utf8).write(to: url)
        let selection = try ShortcutFileCopy.capture(url)
        #expect(try await ShortcutFileCopy.confirm(selection, check: {}) == selection)
        await #expect(throws: AppleFailure.revoked) {
            try await ShortcutFileCopy.confirm(selection) { throw AppleFailure.revoked }
        }
        await #expect(throws: AppleFailure.conflict) {
            try await ShortcutFileCopy.confirm(selection) {
                try Data("hidden".utf8).write(to: url, options: .atomic)
            }
        }
        #expect(throws: AppleFailure.conflict) { try ShortcutFileCopy(selection) }
        #expect(try Data(contentsOf: url) == Data("hidden".utf8))
    }

    private func fixture(_ tool: String, _ arguments: [String]) throws -> (Process, Pipe) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        try process.run()
        return (process, pipe)
    }

    @Test func controlledOutputNeverReturnsAPrefixOnOverflowOrFailure() async throws {
        // Exercise the reader with disposable system processes, never with a user workflow.
        let (process, pipe) = try fixture("/bin/echo", ["合成"])
        let data = try await ShortcutCLI.collect(process, pipe: pipe, limit: 7, deadline: .now.addingTimeInterval(3))
        #expect(data == Data("合成\n".utf8))
        let (flood, output) = try fixture("/usr/bin/yes", ["synthetic"])
        await #expect(throws: AppleFailure.tooLarge) {
            try await ShortcutCLI.collect(flood, pipe: output, limit: 16, deadline: .now.addingTimeInterval(3))
        }
        let (failed, empty) = try fixture("/usr/bin/false", [])
        await #expect(throws: AppleFailure.unavailable) {
            try await ShortcutCLI.collect(failed, pipe: empty, limit: 16, deadline: .now.addingTimeInterval(3))
        }
    }

    @Test func noFailureIsReportedAsSafeToRepeatAfterLaunch() throws {
        let state = ShortcutCLI.RunState()
        let errors: [AppleFailure] = [.timeout, .cancelled, .offline, .revoked, .tooLarge, .locked, .conflict, .unavailable]
        for error in errors { #expect(state.failure(error) == error) }
        #expect(state.failure(CancellationError()) == .cancelled)
        state.didLaunch()
        for error in errors { #expect(state.failure(error) == .unknown) }
        #expect(state.failure(CancellationError()) == .unknown)
    }

    @Test func interactiveWaitStopsAtDeadlineOrCancellation() async throws {
        let (waiting, output) = try fixture("/bin/sleep", ["4"])
        await #expect(throws: AppleFailure.timeout) {
            try await ShortcutCLI.collect(waiting, pipe: output, limit: 2, deadline: .now.addingTimeInterval(0.08))
        }
        let (stopped, pipe) = try fixture("/bin/sleep", ["4"])
        let task = Task { try await ShortcutCLI.collect(stopped, pipe: pipe, limit: 2, deadline: .now.addingTimeInterval(3)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        for _ in 0..<25 where stopped.isRunning || waiting.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!waiting.isRunning && !stopped.isRunning)
    }
}
