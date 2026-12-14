// Standalone test target compiled only by scripts/macos/test-sandbox.sh.
// Use the real sandbox implementation and substitute only the server-issued permit.
import Darwin
import Foundation
import os

struct OperationPermit: Sendable {
    let script: Data
    let linux: Bool
    func check(process: Data, linux: Bool) throws {
        guard script == process, self.linux == linux else { throw Denied() }
    }
}

struct Denied: Error {}
struct Failed: Error { let check: String }

@main struct Probe {
    static func print(_ message: String) { FileHandle.standardOutput.write(Data((message+"\n").utf8)) }
    static func require(_ condition: Bool, _ check: String) throws {
        if !condition { throw Failed(check: check) }
    }

    static func run(_ script: String, linux: Bool = false, permit: OperationPermit? = nil,
                    validate: @escaping @Sendable () async throws -> Void = {}) async throws -> SandboxResult {
        let input = Data(script.utf8)
        return try await SandboxManager().run(input, linux: linux,
            permit: permit ?? OperationPermit(script: input, linux: linux), validate: validate)
    }

    static func childIDs() -> [pid_t] {
        var ids = [pid_t](repeating: 0, count: 16)
        let n = proc_listchildpids(getpid(), &ids, Int32(MemoryLayout<pid_t>.size * ids.count))
        return n <= 0 ? [] : ids.filter { $0 > 0 }
    }

    static func main() async throws {
        let status = try await run(#"test "$0" = check.sh && printf '%s' "$PWD"; exit 17"#)
        let directory = String(decoding: status.output, as: UTF8.self)
        try require(status.exitCode == 17 && directory.hasPrefix("/private/tmp/aides-check-") &&
                    !FileManager.default.fileExists(atPath: directory), "status, script name or cleanup")
        let secret = try await run(#"printf '%s' "$"# + "{AIDES_PROBE_SECRET-omitted}\"")
        try require(secret.output == Data("omitted".utf8), "host environment visible")
        let boundary = try await run("printf ok" + String(repeating: " ", count: 16_375))
        try require(boundary.output == Data("ok".utf8), "16 KiB boundary")
        for rejected in ["", "a\0b", String(repeating: "a", count: 16_385)] {
            do {
                _ = try await run(rejected)
                throw Failed(check: "invalid script accepted")
            } catch SandboxError.invalidScript {}
        }
        for linux in [true, false] {
            do {
                _ = try await run("printf changed", permit: OperationPermit(script: Data("printf original".utf8), linux: linux))
                throw Failed(check: "mismatched permit")
            } catch is Denied {}
        }
        print("PASS exact input, bounded script, exit status, clean environment and working directory cleanup")
        for script in ["printf forbidden >outside", "printf '' >/dev/tcp/127.0.0.1/1",
                       "(printf forked)", "printf leaked >&9"] {
            let blocked = try await run(script)
            try require(blocked.exitCode != 0, "write, socket, fork or unexpected descriptor")
        }
        do {
            _ = try await run("while :; do printf '0123456789abcdef'; done")
            throw Failed(check: "unbounded output")
        } catch SandboxError.exceededLimit {}
        print("PASS synthetic read/write/loopback/fork denial, closed descriptors and output bound")

        for cancel in [true, false] {
            let active = OSAllocatedUnfairLock(initialState: true)
            let pending = Task {
                try await run("while :; do :; done") {
                    guard active.withLock({ $0 }) else { throw Denied() }
                }
            }
            // Wait for the actual busy loop, past the short, built-in preflight.
            var pid: pid_t?
            for _ in 0..<80 {
                if let candidate = childIDs().first {
                    try await Task.sleep(for: .milliseconds(120))
                    if childIDs().contains(candidate) { pid = candidate; break }
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            guard let pid else { pending.cancel(); throw Failed(check: "no long-running child") }
            if cancel { pending.cancel() } else { active.withLock { $0 = false } }
            do {
                _ = try await pending.value
                throw Failed(check: "late completion")
            } catch is CancellationError where cancel {
            } catch is Denied where !cancel {}
            try require(kill(pid, 0) != 0 && errno == ESRCH && childIDs().isEmpty, "orphan after stop")
        }
        let started = ContinuousClock.now
        do {
            let limited = try await run("while :; do :; done")
            try require(limited.exitCode != 0, "CPU limit")
        } catch SandboxError.exceededLimit {}
        try require(started.duration(to: .now) < .seconds(10), "CPU limit")
        print("PASS cancellation, live revocation, PID reaping and CPU limit")
        do {
            _ = try await run("printf 'wrong environment'", linux: true)
            throw Failed(check: "missing Linux helper did not fail closed")
        } catch SandboxError.linuxUnavailable {}
        print("PASS missing Linux helper never ran the script on macOS")
    }
}
