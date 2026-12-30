import Darwin
import Foundation
import Testing
@testable import AidesServer

@Suite(.serialized)
struct HostTerminalTests {
    private func isolated(timeout: Duration = .seconds(10),
                          _ run: (HostTerminal, URL) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/aides-terminal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminal(directory: root, timeout: timeout)
        do {
            try await run(terminal, root)
        } catch {
            await terminal.close()
            throw error
        }
        await terminal.close()
    }

    private func collect(_ terminal: HostTerminal, _ first: TerminalFrame,
                         until marker: String? = nil) async throws -> (String, Int32?) {
        var frame = first
        var output = ""
        let deadline = ContinuousClock.now + .seconds(6)
        while true {
            #expect(frame.text.utf8.count <= 6_000)
            #expect(frame.running == (frame.exitCode == nil))
            output += frame.text
            if let marker, output.contains(marker) { break }
            if !frame.running && !frame.truncated { break }
            try #require(ContinuousClock.now < deadline)
            frame = try await terminal.read(id: first.id)
        }
        if let marker { try #require(output.contains(marker)) }
        return (output, frame.exitCode)
    }

    private func expectGone(_ processes: [pid_t]) async throws {
        try #require(!processes.isEmpty && processes.allSatisfy { $0 > 1 })
        for pid in processes {
            for _ in 0..<100 where kill(pid, 0) == 0 {
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(kill(pid, 0) == -1 && errno == ESRCH)
        }
    }

    @Test func shellTTYArgumentsDirectoryAndExit() async throws {
        try await isolated { terminal, root in
            let subdirectory = root.appending(path: "工作 目录")
            try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
            let first = try await terminal.start(command: #"""
                test -t 0 && test -t 1 && test -t 2 || exit 80
                cd -- '工作 目录' || exit 81
                printf '%s\n' "$PWD"
                printf 'stderr\n' >&2
                printf 'controlling\n' >/dev/tty
                stty size
                /usr/bin/printf '%s\n' 'A $B * 岸'
                exit 21
                """#)
            let (text, code) = try await collect(terminal, first)
            #expect(text == subdirectory.path + "\nstderr\ncontrolling\n32 100\nA $B * 岸\n")
            #expect(code == 21)
            let drained = try await terminal.read(id: first.id)
            #expect(drained.text.isEmpty && !drained.truncated && drained.exitCode == 21)
        }
    }

    @Test func noHostEnvironmentStartupOrOpenFiles() async throws {
        try await isolated { terminal, root in
            let rc = root.appending(path: ".zshenv")
            try Data("exit 39\n".utf8).write(to: rc)
            let file = try FileHandle(forReadingFrom: rc)
            let fd = fcntl(file.fileDescriptor, F_DUPFD, 71)
            try #require(fd >= 71)
            defer { Darwin.close(fd) }
            try #require(fcntl(fd, F_GETFD) & FD_CLOEXEC == 0)
            let first = try await terminal.start(command: """
                [[ -e /dev/fd/\(fd) ]] && exit 50
                [[ -n $AIDES_TERMINAL_SYNTHETIC || -n $SSH_AUTH_SOCK || -n $AIDES_ENABLE_MLX ]] && exit 51
                [[ $HOME == $PWD && $TMPDIR == "$PWD/" && $HISTFILE == /dev/null ]] || exit 52
                printf clean
                """)
            let (text, code) = try await collect(terminal, first)
            #expect(text == "clean")
            #expect(code == 0)
        }
    }

    @Test func exactInteractiveInputRetainsStateAfterReadDeadline() async throws {
        try await isolated { terminal, root in
            let first = try await terminal.start(command: #"""
                stty -echo
                mkdir sub && cd sub || exit 59
                printf ready
                IFS= read -r left
                printf next
                IFS= read -r right
                printf '%s|%s|%s' "$left" "$right" "$PWD"
                """#)
            _ = try await collect(terminal, first, until: "ready")
            let silent = try await terminal.read(id: first.id)
            #expect(silent.running && silent.text.isEmpty)
            let partial = try await terminal.write(id: first.id, input: "  A ")
            #expect(partial.running && partial.text.isEmpty)
            let second = try await terminal.write(id: first.id, input: "🪴  \n")
            _ = try await collect(terminal, second, until: "next")
            let last = try await terminal.write(id: first.id, input: "B\n")
            let (text, code) = try await collect(terminal, last)
            #expect(text == "  A 🪴  |B|" + root.appending(path: "sub").path)
            #expect(code == 0)
        }
    }

    @Test func interruptThroughControllingTerminal() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: "stty -echo; printf ready; exec /bin/sleep 15")
            _ = try await collect(terminal, first, until: "ready")
            let signalled = try await terminal.write(id: first.id, input: "\u{3}")
            let (_, code) = try await collect(terminal, signalled)
            #expect(code == 128 + SIGINT)
        }
    }

    @Test func continueAfterExitAndRetainUnbrokenUTF8() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: "printf '%05999d🐚%013000d' 2 7")
            let (text, code) = try await collect(terminal, first)
            let expected = String(repeating: "0", count: 5998) + "2🐚" + String(repeating: "0", count: 12999) + "7"
            #expect(text.utf8.count == expected.utf8.count)
            let matches = text == expected
            #expect(matches)
            #expect(code == 0)
        }
    }

    @Test func turnIsolationRestartAndIdempotentRevocation() async throws {
        try await isolated { first, root in
            let job = try await first.start(command: "sleep 20 & printf '%s %s ready' $$ $!; wait")
            let (text, _) = try await collect(first, job, until: "ready")
            let children = text.split(separator: " ").compactMap { pid_t($0) }
            try #require(children.count == 2)
            let next = HostTerminal(directory: root)
            await #expect(throws: TerminalAccessError.missing) { try await next.read(id: job.id) }
            await #expect(throws: TerminalAccessError.missing) { try await next.write(id: job.id, input: "x") }
            await #expect(throws: TerminalAccessError.missing) { try await next.stop(id: job.id) }
            let pending = Task { try await first.read(id: job.id) }
            try await Task.sleep(for: .milliseconds(45))
            async let revoked: Void = first.close()
            await first.close()
            await revoked
            await #expect(throws: TerminalAccessError.closed) { try await pending.value }
            try await expectGone(children)
            await #expect(throws: TerminalAccessError.closed) { try await first.start(command: "exit 1") }
            await #expect(throws: TerminalAccessError.closed) { try await first.read(id: job.id) }
            await #expect(throws: TerminalAccessError.closed) { try await first.write(id: job.id, input: "x") }
            await #expect(throws: TerminalAccessError.closed) { try await first.stop(id: job.id) }
            await next.close()
        }
    }

    @Test func stopGroupDoesNotInterruptAnotherSession() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: "sleep 20 & printf '%s %s ready' $$ $!; wait")
            let (text, _) = try await collect(terminal, first, until: "ready")
            let other = try await terminal.start(command: "stty -echo; printf ok; read v; print -nr -- \"$v\"")
            _ = try await collect(terminal, other, until: "ok")
            let stopped = try await terminal.stop(id: first.id)
            #expect(!stopped.running && stopped.exitCode == 128 + SIGKILL)
            let again = try await terminal.stop(id: first.id)
            #expect(stopped.exitCode == again.exitCode)
            try await expectGone(text.split(separator: " ").compactMap { pid_t($0) })
            let remaining = try await terminal.write(id: other.id, input: "alive\n")
            let (result, code) = try await collect(terminal, remaining)
            #expect(result == "alive" && code == 0)
        }
    }

    @Test func timeoutEvenWhenNoOneReads() async throws {
        try await isolated(timeout: .seconds(1)) { terminal, _ in
            let first = try await terminal.start(command: "printf '%s ready' $$; exec sleep 15")
            let (text, _) = try await collect(terminal, first, until: "ready")
            try await Task.sleep(for: .milliseconds(1150))
            try await expectGone(text.split(separator: " ").compactMap { pid_t($0) })
            let done = try await terminal.read(id: first.id)
            #expect(!done.running && done.exitCode == 124)
        }
    }

    @Test func cancelledReaderReapsProcess() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: "printf '%s ready' $$; exec sleep 15")
            let (text, _) = try await collect(terminal, first, until: "ready")
            let reader = Task { try await terminal.read(id: first.id) }
            try await Task.sleep(for: .milliseconds(40))
            await #expect(throws: TerminalAccessError.busy) { try await terminal.read(id: first.id) }
            reader.cancel()
            await #expect(throws: CancellationError.self) { try await reader.value }
            try await expectGone(text.split(separator: " ").compactMap { pid_t($0) })
        }
    }

    @Test func malformedCommandsAndConcurrentCapacity() async throws {
        try await isolated { terminal, _ in
            for command in [" ", "exit 0\0", String(repeating: "x", count: 65_537)] {
                await #expect(throws: TerminalAccessError.invalid) { try await terminal.start(command: command) }
            }
            try await withThrowingTaskGroup(of: TerminalFrame.self) { group in
                for _ in 0..<4 { group.addTask { try await terminal.start(command: "exec sleep 15") } }
                var sessions = Set<UUID>()
                for try await frame in group { sessions.insert(frame.id) }
                #expect(sessions.count == 4)
                await #expect(throws: TerminalAccessError.busy) { try await terminal.start(command: "exit 0") }
                let id = try #require(sessions.first)
                let large = String(repeating: "x", count: 16_385)
                await #expect(throws: TerminalAccessError.invalid) { try await terminal.write(id: id, input: large) }
                _ = try await terminal.stop(id: id)
                await #expect(throws: TerminalAccessError.missing) { try await terminal.write(id: id, input: "late") }
                let (_, code) = try await collect(terminal, terminal.start(command: "exit 37"))
                #expect(code == 37)
            }
        }
    }
}
