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
        let started = ContinuousClock.now
        var failedExit: Int32?
        do {
            let child = try withDirectory { fd in
                try ComponentProcess(program: program, arguments: arguments, directory: fd, timeout: timeout,
                                     commandDiagnostics: commandCapture != nil)
            }
            defer { child.finish() }
            async let diagnostics = child.receiveDiagnostics()
            let bytes = try await child.receive(line: false, limit: 64 << 10)
            let errors = try await diagnostics
            let code = try await child.wait()
            guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
            _ = try withDirectory { _ in () }
            try await recheck(actual)
            guard code == 0 else {
                failedExit = code
                throw ComponentAdapterError.failed
            }
            guard let text = String(data: bytes, encoding: .utf8) else {
                throw ComponentAdapterError.failed
            }
            commandCapture?.record(started, .exited, code: code, stdout: bytes, stderr: errors)
            return .object(["exitCode":.number(Double(code)), "output":.string(text)])
        } catch {
            let outcome: CommandDisplay.Outcome
            switch error {
            case is CancellationError: outcome = .cancelled
            case ComponentAdapterError.limit: outcome = .now >= deadline ? .timedOut : .limit
            default: outcome = .unavailable
            }
            if let failedExit {
                commandCapture?.record(started, .exited, code: failedExit)
            } else {
                commandCapture?.record(started, outcome)
            }
            throw error
        }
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
                    try await serviceScript(child, allowed:allowed, until:until)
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

    // Leave time for the sibling read and final rendering within the same
    // eight-second broker deadline. No retries or extra calls are granted.
    private func inspectionRead(_ id: String, _ arguments: CJ, until: ContinuousClock.Instant) async throws -> CJ {
        let remaining = ContinuousClock.now.duration(to:until) - .milliseconds(500)
        guard remaining > .zero else { throw GitHubReadFailure.unavailable }
        return try await withThrowingTaskGroup(of:CJ.self) { group in
            group.addTask { try await read(id,arguments) }
            group.addTask {
                try await Task.sleep(for:min(remaining,.seconds(3)))
                throw GitHubReadFailure.unavailable
            }
            defer { group.cancelAll() }
            // Across eight reads leave room in the four MiB pipe budget for
            // the final one MiB frame, the script and the bounded requests.
            guard let result = try await group.next(),
                  try JSONEncoder().encode(result).count <= 352 << 10 else { throw GitHubReadFailure.failed }
            return result
        }
    }

    private func serviceScript(_ child: ComponentProcess, allowed: Set<String>, until: ContinuousClock.Instant) async throws -> ComponentJSON {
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
                do {
                    let response: CJ
                    if githubInspection { response = try await inspectionRead(id,arguments,until:until) }
                    else { response = try await read(id,arguments) }
                    try await recheck(body)
                    try await child.write(response)
                } catch let failure as GitHubReadFailure where githubInspection {
                    try await recheck(body)
                    try await child.writeBytes(Data(("!" + failure.rawValue + "\n").utf8))
                }
            default: throw ComponentAdapterError.invalid
            }
        }
        throw ComponentAdapterError.limit
    }
}
