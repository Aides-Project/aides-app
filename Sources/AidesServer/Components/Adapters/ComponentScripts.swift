import AidesCore
import Foundation

extension ComponentAdapterHost {
    func command(_ execution: ComponentJSON, actual: ComponentJSON, timeout: Duration = .seconds(3)) async throws -> ComponentJSON {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now + timeout
        guard let program = execution["program"]?.stringValue else { throw ComponentAdapterError.invalid }
        let arguments = try execution.adapterStrings("arguments")
        guard ComponentExecutionContract.allowsProgram(program, arguments:arguments) else {
            throw ComponentAdapterError.denied
        }
        let child = try withDirectory { fd in
            try ComponentProcess(program: program, arguments: arguments, directory: fd, timeout: timeout)
        }
        defer { child.finish() }
        let bytes = try await child.receive(line: false, limit: 64 << 10)
        let code = try await child.wait()
        guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
        guard code == 0, let text = String(data: bytes, encoding: .utf8) else { throw ComponentAdapterError.failed }
        _ = try withDirectory { _ in () }
        try await recheck(actual)
        return .object(["exitCode":.number(Double(code)), "output":.string(text)])
    }

    private func runner() throws -> String {
        #if DEBUG
        if let testRunnerURL { return testRunnerURL.resolvingSymlinksInPath().path }
        #endif
        guard let host = Bundle.main.executableURL else { throw ComponentAdapterError.unavailable }
        let url = host.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("AidesComponentRunner")
        guard url.resolvingSymlinksInPath() == url, FileManager.default.isExecutableFile(atPath: url.path) else {
            throw ComponentAdapterError.unavailable
        }
        return url.path
    }

    func javascript(_ source: String, execution: ComponentJSON, input: ComponentJSON) async throws -> ComponentJSON {
        let allowed = try Set(execution.adapterStrings("reads"))
        let child = try ComponentProcess(program: runner())
        defer { child.finish() }
        try await child.write(.object(["source":.string(source), "config": config, "context":context, "resources": publicResources, "input":input]))
        // A revoked binding or expired broker call must cancel the current
        // child even when it is computing without asking for another read.
        let until = ContinuousClock.now + .seconds(8)
        return try await withThrowingTaskGroup(of: ComponentJSON.self) { jobs in
            jobs.addTask {
                try await withTaskCancellationHandler {
                    try await serviceScript(child, allowed:allowed)
                } onCancel: { child.finish() }
            }
            jobs.addTask {
                let request = ComponentJSON.object(["execution":execution, "input":input])
                while ContinuousClock.now < until {
                    try await Task.sleep(for:.milliseconds(100))
                    try await recheck(request)
                }
                throw ComponentAdapterError.limit
            }
            defer { jobs.cancelAll() }
            guard let result = try await jobs.next() else { throw ComponentAdapterError.failed }
            return result
        }
    }

    private func serviceScript(_ child: ComponentProcess, allowed: Set<String>) async throws -> ComponentJSON {
        for index in 0...8 {
            let line = try await child.receive(line: true)
            guard let kind = line.first, let body = try? JSONDecoder().decode(ComponentJSON.self, from: line.dropFirst())
            else { throw ComponentAdapterError.invalid }
            switch kind {
            case 61: // = final value
                guard try await child.wait() == 0 else { throw ComponentAdapterError.failed }
                return body
            case 63: // ? requested read, not a capability
                guard index < 8, let id = body["id"]?.stringValue, allowed.contains(id),
                      let arguments = body["input"], arguments.objectValue != nil else { throw ComponentAdapterError.denied }
                try await recheck(body)
                let response = try await read(id, arguments)
                try await recheck(body)
                try await child.write(response)
            default: throw ComponentAdapterError.invalid
            }
        }
        throw ComponentAdapterError.limit
    }
}
