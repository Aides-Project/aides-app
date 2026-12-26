import AidesCore
import Darwin
import Foundation

@main
struct CanvasRunnerCheck {
    enum Failure: Error { case unexpected, leaked }

    static func request(_ script: String, initial: Bool = false, input: ComponentJSON = .object([:])) -> CanvasInvocation {
        CanvasInvocation(script: script, input: input, state: .object(["x": .number(2)]),
                         event: initial ? nil : CanvasEvent(id: "step", value: .number(3), sequence: 1))
    }

    static func rejects(_ request: CanvasInvocation) async throws {
        do { _ = try await CanvasRunner.run(request) }
        catch is CanvasRunnerError { return }
        catch is CanvasValidationError { return }
        throw Failure.unexpected
    }

    static func main() async {
        do { try await test() }
        catch { print("FAIL", error); exit(1) }
    }

    static func test() async throws {
        let first = request("state.x *= input.n; if(event !== null) throw 1; return {state};",
                            initial: true, input: .object(["n": .number(21)]))
        if CommandLine.arguments.contains("--deny") {
            do { _ = try await CanvasRunner.run(first) }
            catch CanvasRunnerError.unavailable { print("OK rejected before execution"); return }
            throw Failure.unexpected
        }
        let start = ContinuousClock.now
        let firstResult = try await CanvasRunner.run(first)
        guard firstResult.state["x"] == .number(42) else { throw Failure.unexpected }
        print("OK initialize", start.duration(to: .now))
        let event = request("""
            if (['process','__broker','__sdk','require','os','std','read','write','document','window','WebSocket',
                 'XMLHttpRequest','fetch','navigator','localStorage','Deno','Bun','cookie','console','print',
                 'inherited'].some(key => key in globalThis) || event.id !== 'step' || event.sequence !== 1) throw 1;
            globalThis.inherited = 123;
            state.x += event.value;
            return {state};
            """)
        let events = ContinuousClock.now
        for _ in 1...12 {
            guard try await CanvasRunner.run(event).state["x"] == .number(5) else { throw Failure.leaked }
        }
        print("OK fresh contexts, no host or broker APIs, 12 events", events.duration(to: .now))

        let big = ComponentJSON.string(String(repeating: "A", count: 60_000))
        let large = request("state.n=input.rows.length; state.text=input.rows.slice(0,2); return {state};",
                            initial: true, input: .object(["rows": .array(Array(repeating: big, count: 32))]))
        guard try await CanvasRunner.run(large).state["n"] == .number(32) else { throw Failure.unexpected }
        print("OK bounded large request and response")

        for script in ["return fetch('denied')", "return __broker({})", "return require('os')",
                       "return {state, approval:true}", "return {state:{a:'x'.repeat(1048577)}}",
                       "return {state:{n:new ArrayBuffer(48*1024*1024).byteLength}}",
                       "state.ref=state; return {state}", "throw Error('untrusted')", "invalid syntax!"] {
            try await rejects(request(script))
        }
        print("OK denied host calls, extra fields, output cap, heap, cycles, syntax and exceptions")

        let stuck = request("while(true){}")
        let timeout = ContinuousClock.now
        try await rejects(stuck)
        guard timeout.duration(to: .now) < .seconds(1) else { throw Failure.unexpected }
        print("OK event deadline", timeout.duration(to: .now))

        // The deadline must also work when QuickJS cannot run its interrupt handler.
        for signal in [SIGSTOP, SIGKILL] {
            let start = ContinuousClock.now
            let task = Task { try await CanvasRunner.run(stuck) }
            try await Task.sleep(for: .milliseconds(80))
            var ids = [pid_t](repeating: 0, count: 4)
            guard proc_listchildpids(getpid(), &ids, Int32(MemoryLayout<pid_t>.size * ids.count)) > 0,
                  ids.filter({ $0 > 0 }).count == 1, let id = ids.first(where: { $0 > 0 }),
                  kill(id, signal) == 0 else { throw Failure.unexpected }
            do { _ = try await task.value; throw Failure.unexpected }
            catch CanvasRunnerError.limit where signal == SIGSTOP {}
            catch CanvasRunnerError.failed where signal == SIGKILL {}
            guard start.duration(to: .now) < .seconds(1) else { throw Failure.unexpected }
            print("OK interrupted child", signal, start.duration(to: .now))
        }

        let cancel = ContinuousClock.now
        let child = Task { try await CanvasRunner.run(request("while(true){}", initial: true)) }
        try await Task.sleep(for: .milliseconds(75))
        child.cancel()
        do { _ = try await child.value; throw Failure.unexpected }
        catch is CancellationError {}
        guard cancel.duration(to: .now) < .seconds(1) else { throw Failure.unexpected }
        print("OK cancel", cancel.duration(to: .now))

        let children = (0..<4).map { _ in Task { try await CanvasRunner.run(request("while(true){}", initial: true)) } }
        try await Task.sleep(for: .milliseconds(90))
        do { _ = try await CanvasRunner.run(first); throw Failure.unexpected }
        catch CanvasRunnerError.limit {}
        for child in children { child.cancel(); _ = try? await child.value }
        guard try await CanvasRunner.run(first) == firstResult else { throw Failure.unexpected }
        var status: Int32 = 0
        guard waitpid(-1, &status, WNOHANG) == -1, errno == ECHILD else { throw Failure.unexpected }
        print("OK four-process cap, restart, no live or unreaped children")
        var usage = rusage()
        guard getrusage(RUSAGE_CHILDREN, &usage) == 0 else { throw Failure.unexpected }
        print("Child peak resident bytes", usage.ru_maxrss)
    }
}
