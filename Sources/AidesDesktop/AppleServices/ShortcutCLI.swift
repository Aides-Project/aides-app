import AidesCore
import Darwin
import Foundation
import Synchronization

typealias ShortcutCheck = @Sendable () async throws -> Void

struct ShortcutCatalog: Sendable {
    let items: [ShortcutIdentity]
    let version: String

    func require(_ item: ShortcutIdentity, _ expected: String) throws {
        guard version == expected, items.contains(item) else { throw AppleFailure.conflict }
    }
}

protocol ShortcutProvider: Sendable {
    func status() async -> AppleServiceStatus
    func list(expires: Date, check: @escaping ShortcutCheck) async throws -> ShortcutCatalog
    func view(_ item: ShortcutIdentity, version: String, expires: Date, check: @escaping ShortcutCheck) async throws
    func run(_ item: ShortcutIdentity, version: String, input: ShortcutPayload, output: ShortcutOutput,
             expires: Date, check: @escaping ShortcutCheck) async throws -> Data
}

enum ShortcutPayload: Sendable, Equatable {
    case none, text(Data), file(ComponentFilePin)
}

struct ShortcutCLI: ShortcutProvider {
    /// One marker per broker invocation. No retry or fallback by name,
    /// including when the postflight session or result can no longer be verified.
    final class RunState: Sendable {
        private let started = Mutex(false)

        func didLaunch() { started.withLock { $0 = true } }

        func failure(_ error: any Error) -> AppleFailure {
            if started.withLock({ $0 }) { return .unknown }
            return error as? AppleFailure ?? (error is CancellationError ? .cancelled : .unavailable)
        }
    }

    func status() async -> AppleServiceStatus { await AppleAutomation.status(.shortcuts) }

    func list(expires: Date, check: @escaping ShortcutCheck) async throws -> ShortcutCatalog {
        try await AppleAutomation.withShortcuts { executable in
            try await catalog(executable, expires: expires, check: check)
        }
    }

    private func catalog(_ executable: URL, expires: Date, check: ShortcutCheck) async throws -> ShortcutCatalog {
        try await check()
        let service = await status()
        guard service.access == .authorized, let version = service.version else { throw AppleFailure.unavailable }
        try await check()
        let bytes = try await invoke(executable, .list, expires: expires)
        try await check()
        return try ShortcutCatalog(items: ShortcutIdentity.parse(bytes), version: version)
    }

    func view(_ item: ShortcutIdentity, version: String, expires: Date, check: @escaping ShortcutCheck) async throws {
        try await AppleAutomation.withShortcuts { executable in
            try await catalog(executable, expires: expires, check: check).require(item, version)
            try await check()
            // view is name-only. Parsing excluded option names and duplicates.
            _ = try await invoke(executable, .view(item.name), expires: expires)
            try await check()
        }
    }

    func run(_ item: ShortcutIdentity, version: String, input: ShortcutPayload, output: ShortcutOutput,
             expires: Date, check: @escaping ShortcutCheck) async throws -> Data {
        let state = RunState()
        do {
            return try await AppleAutomation.withShortcuts { executable in
                try await check()
                let copy: ShortcutFileCopy?
                let text: Data?
                switch input {
                case .none: copy = nil; text = nil
                case .text(let bytes): copy = nil; text = bytes
                case .file(let selected): copy = try ShortcutFileCopy(selected); text = nil
                }
                defer { copy?.remove() }
                // Re-resolve after any panel, queue wait or file preparation.
                try await catalog(executable, expires: expires, check: check).require(item, version)
                try await check()
                let bytes = try await invoke(executable, .run(item.id, copy, output), text: text, expires: expires) {
                    state.didLaunch()
                }
                try await check()
                try await catalog(executable, expires: expires, check: check).require(item, version)
                return bytes
            }
        } catch {
            // Once the tool started, even cancellation or a CLI failure cannot
            // establish whether an external action already took place.
            throw state.failure(error)
        }
    }

    enum Command {
        case list, view(String), run(UUID, ShortcutFileCopy?, ShortcutOutput)

        var arguments: [String] {
            switch self {
            case .list: return ["list", "--show-identifiers"]
            case .view(let name): return ["view", name]
            case .run(let id, let copy, let output):
                var args = ["run", id.uuidString]
                if let copy { args += ["--input-path", copy.url.path] }
                if output == .text { args += ["--output-type", "public.utf8-plain-text"] }
                return args
            }
        }

        var budget: Int? {
            switch self {
            case .list: ShortcutIdentity.listLimit
            case .run(_, _, .text): ShortcutScope.outputLimit
            default: nil
            }
        }
    }

    private func invoke(_ executable: URL, _ command: Command, text: Data? = nil,
                        expires: Date, started: () -> Void = {}) async throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = command.arguments
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        if let text {
            guard !text.isEmpty, text.count <= 4096 else { throw AppleFailure.invalid }
            // Preload only one small pipe buffer. Data is never an argument.
            let input = Pipe()
            try input.fileHandleForWriting.write(contentsOf: text)
            try input.fileHandleForWriting.close()
            process.standardInput = input.fileHandleForReading
        }
        let pipe = command.budget.map { _ in Pipe() }
        if let pipe { process.standardOutput = pipe }
        else { process.standardOutput = FileHandle.nullDevice }
        let deadline = min(expires.addingTimeInterval(-1), Date.now.addingTimeInterval(40))
        try Task.checkCancellation()
        guard deadline > .now else { throw AppleFailure.timeout }
        do { try process.run() } catch { throw AppleFailure.unavailable }
        started()
        return try await Self.collect(process, pipe: pipe, limit: command.budget ?? 0, deadline: deadline)
    }

    /// Poll nonblocking stdout, including EOF, without ever waiting on the UI
    /// thread. Never collect stderr, which can include private workflow data.
    static func collect(_ process: Process, pipe: Pipe?, limit: Int, deadline: Date) async throws -> Data {
        let fd = pipe?.fileHandleForReading.fileDescriptor
        defer {
            if process.isRunning { process.terminate() }
            try? pipe?.fileHandleForReading.close()
        }
        if let fd, fcntl(fd, F_SETFL, O_NONBLOCK) == -1 { throw AppleFailure.unavailable }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var eof = fd == nil
        let until = ContinuousClock.now + .seconds(max(0, deadline.timeIntervalSinceNow))
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < until, Date.now < deadline else { throw AppleFailure.timeout }
            if !eof, let fd {
                let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if n > 0 {
                    guard data.count + n <= limit else { throw AppleFailure.tooLarge }
                    data.append(contentsOf: buffer.prefix(n))
                    continue
                }
                if n == 0 { eof = true }
                else if errno != EAGAIN && errno != EINTR { throw AppleFailure.unavailable }
            }
            if eof && !process.isRunning {
                guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw AppleFailure.unavailable }
                return data
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}
