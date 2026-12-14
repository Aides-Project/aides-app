// Test-only AidesServer stand-in. The helper is the real separate, signed VM host.
import Darwin
import Foundation

struct OperationPermit: Sendable {
    let script: Data
    func check(process: Data, linux: Bool) throws {
        guard process == script, linux else { throw Failure() }
    }
}
private struct Failure: Error {}

@main private struct Probe {
    static func run(_ command: String) async throws -> SandboxResult {
        let input = Data(command.utf8)
        return try await SandboxManager().run(input, linux: true, permit: OperationPermit(script: input), validate: {})
    }

    static func main() async {
        let mode = CommandLine.arguments.last
        let trusted = VMIdentity.helper(server: getpid()) != nil
        if trusted != (mode != "--missing") {
            print("FAILED peer identity", trusted)
            exit(1)
        }
        do {
            if mode == "--missing" || mode == "--corrupt" {
                do {
                    _ = try await run("printf wrong-host")
                    throw Failure()
                } catch SandboxError.linuxUnavailable {}
                print("PASS missing or untrusted VM support failed closed")
                return
            }
            if mode == "--busy" {
                _ = try await run("/bin/sleep 120")
                throw Failure()
            }
            let first = try await run("""
                test "$(uname -s)" = Linux
                test "$(id -u)" = 65534
                test ! -e /Users
                test ! -e /private/tmp
                test -z "${AIDES_PROBE_SECRET-}"
                test -f check.sh
                test "$(ls /sys/class/net)" = lo
                if grep -q virtiofs /proc/self/mountinfo; then exit 8; fi
                routes="$(/bin/busybox ip route)"
                test -z "$routes"
                test "$(awk '/^CapEff:/{print $2}' /proc/self/status)" = 0000000000000000
                printf local >disposable
                printf 'guest-ok'
                exit 13
                """)
            guard first.exitCode == 13, first.output == Data("guest-ok".utf8) else {
                print("Unexpected result", first.exitCode, String(decoding: first.output, as: UTF8.self))
                throw Failure()
            }
            let check = "test ! -e disposable; printf fresh"
            let second = try await run(check + String(repeating: " ", count: 16_384 - check.utf8.count))
            guard second.exitCode == 0, second.output == Data("fresh".utf8) else { throw Failure() }
            print("PASS real Linux, no host mounts, no external NIC, non-root, bounded return, fresh VM")
            let start = ContinuousClock.now
            do {
                _ = try await run("/bin/sleep 120")
                throw Failure()
            } catch SandboxError.timedOut {}
            guard start.duration(to: .now) < .seconds(11) else { throw Failure() }
            let pending = Task { try await run("/bin/sleep 120") }
            try await Task.sleep(for: .seconds(1))
            pending.cancel()
            do {
                _ = try await pending.value
                throw Failure()
            } catch is CancellationError {}
            print("PASS guest timeout and cancellation")
        } catch {
            print("FAILED", error)
            exit(1)
        }
    }
}
