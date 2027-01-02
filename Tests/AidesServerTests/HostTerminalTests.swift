import Darwin
import Foundation
import Testing
@testable import AidesServer

@Suite(.serialized)
struct HostTerminalTests {
    func isolated(timeout: Duration? = .seconds(10),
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

    func collect(_ terminal: HostTerminal, _ first: TerminalFrame,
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
        try await isolated { terminal, root in
            let first = try await terminal.start(command: "sleep 20 & printf '%s %s ready' $$ $!; wait; print ran > overrun")
            let (text, _) = try await collect(terminal, first, until: "ready")
            let other = try await terminal.start(command: "stty -echo; printf ok; read v; print -nr -- \"$v\"")
            _ = try await collect(terminal, other, until: "ok")
            let stopped = try await terminal.stop(id: first.id)
            #expect(!stopped.running && stopped.exitCode == 128 + SIGKILL)
            let again = try await terminal.stop(id: first.id)
            #expect(stopped.exitCode == again.exitCode)
            try await expectGone(text.split(separator: " ").compactMap { pid_t($0) })
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "overrun").path))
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

    @Test func malformedCommandsAndParallelPTYs() async throws {
        try await isolated { terminal, _ in
            for command in [" ", "exit 0\0", String(repeating: "x", count: 65_537)] {
                await #expect(throws: TerminalAccessError.invalid) { try await terminal.start(command: command) }
            }
            try await withThrowingTaskGroup(of: TerminalFrame.self) { group in
                for _ in 0..<5 { group.addTask { try await terminal.start(command: "exec sleep 15") } }
                var sessions = Set<UUID>()
                for try await frame in group { sessions.insert(frame.id) }
                #expect(sessions.count == 5)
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

    @Test func persistentShellAcrossSeparateCommands() async throws {
        try await isolated { terminal, root in
            let first = try await terminal.start(command: "stty -echo; printf ready; exec /bin/zsh -f +m +o zle +o promptsp -i")
            _ = try await collect(terminal, first, until: "ready")
            let setup = try await terminal.write(id: first.id, input: "mkdir room && cd room && value='two words'; printf set-up\n")
            _ = try await collect(terminal, setup, until: "set-up")
            let command = try await terminal.write(id: first.id, input: "printf '%s:%s' \"$value\" \"$PWD\"; exit 19\n")
            let (text, code) = try await collect(terminal, command)
            let retained = text.hasSuffix("two words:" + root.appending(path: "room").path)
            #expect(retained)
            #expect(code == 19)
        }
    }

    @Test func foregroundAndBackgroundJobGroupsStopTogether() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: """
                setopt monitor || exit 74
                sleep 16 & a=$!
                sleep 16 & b=$!
                printf '%s %s %s ready' $$ $a $b
                wait
                """)
            let (text, _) = try await collect(terminal, first, until: "ready")
            let children = text.split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }.suffix(3)
            try #require(children.count == 3)
            #expect(Set(children.map { getpgid($0) }).count > 1)
            await terminal.close()
            try await expectGone(Array(children))
        }
    }

    @Test func naturalExitCleansUpJobsAndSignalsAreReported() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: "sleep 16 & printf '%s' $!; exit 12")
            let (text, code) = try await collect(terminal, first)
            #expect(code == 12)
            try await expectGone([try #require(pid_t(text))])
            let signalled = try await terminal.start(command: "kill -TERM $$")
            let (_, status) = try await collect(terminal, signalled)
            #expect(status == 128 + SIGTERM)
        }
    }

    @Test func noisyJobCannotStarveRevocation() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: "printf '%s ready' $$; for n in {1..300}; do printf '%08192d' 0; done; sleep 15")
            let (text, _) = try await collect(terminal, first, until: "ready")
            let pid = try #require(pid_t(text.prefix(while: \.isNumber)))
            try await Task.sleep(for: .milliseconds(200))
            let start = ContinuousClock.now
            await terminal.close()
            let elapsed = start.duration(to: .now)
            #expect(elapsed < .seconds(2))
            try await expectGone([pid])
        }
    }

    @Test func droppedOwnerDoesNotLeakAProcess() async throws {
        try await isolated { _, root in
            func launch() async throws -> pid_t {
                let owner = HostTerminal(directory: root)
                let job = try await owner.start(command: "printf '%s ready' $$; exec sleep 15")
                let (text, _) = try await collect(owner, job, until: "ready")
                return try #require(pid_t(text.prefix(while: \.isNumber)))
            }
            let pid = try await launch()
            try await expectGone([pid])
        }
    }

    @Test func silentStartAcceptsInputAfterControllerIsReady() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: "stty -echo; IFS= read -r word; printf 'input=%s' \"$word\"")
            #expect(first.running && first.text.isEmpty)
            let next = try await terminal.write(id: first.id, input: "teal\n")
            let (text, code) = try await collect(terminal, next)
            #expect(text == "input=teal")
            #expect(code == 0)
        }
    }

    @Test func stopIncludesLiveChildInItsOwnSession() async throws {
        try await isolated { terminal, _ in
            // This child has no controlling tty or shared process group. It stays
            // below our shell, and also has a short self-imposed test deadline.
            let first = try await terminal.start(command: """
                /usr/bin/python3 -I -B -S -c 'import os,time; os.setsid(); print(os.getpid(), "ready", flush=True); time.sleep(5)'
                exit 0
                """)
            let (text, _) = try await collect(terminal, first, until: "ready")
            let child = try #require(pid_t(text.prefix(while: \.isNumber)))
            try #require(getsid(child) == child)
            await terminal.close()
            try await expectGone([child])
        }
    }
}

extension HostTerminalTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AGENT_TOOL_PTY_LONG"] == "fixed"))
    func launchWaitBeyondThirtySecondsIsOneCommand() async throws {
        try await isolated(timeout: nil) { terminal, root in
            let start = ContinuousClock.now
            let done = try await terminal.start(command: "printf once >> launches; /bin/sleep 31; exit 17",
                                                directory: nil, columns: 100, rows: 32, waitSeconds: 45)
            let elapsed = start.duration(to: .now)
            #expect(!done.running && done.text.isEmpty && done.exitCode == 17)
            #expect(elapsed >= .seconds(30) && elapsed < .seconds(45))
            #expect(try Data(contentsOf: root.appending(path: "launches")) == Data("once".utf8))
        }
    }

    @Test func timedLaunchReturnsOnFirstOutputAndShortWaitKeepsTheOriginalPTY() async throws {
        try await isolated { terminal, _ in
            let start = ContinuousClock.now
            let ready = try await terminal.start(command: """
                stty -echo; /bin/sleep 0.65; printf ready; IFS= read -r line; printf '%s' "$line"
                """, directory: nil, columns: 100, rows: 32, waitSeconds: 73)
            let elapsed = start.duration(to: .now)
            #expect(elapsed >= .milliseconds(600) && elapsed < .seconds(4))
            try #require(ready.running && ready.text == "ready" && !ready.starting)
            let read = try await terminal.read(id: ready.id, waitSeconds: 0)
            #expect(read.id == ready.id && read.text.isEmpty && read.running)
            let final = try await terminal.write(id: read.id, input: "submitted\n")
            let (text, code) = try await collect(terminal, final)
            #expect(text == "submitted" && code == 0)
        }
    }

    @Test func exitObservationDrainsProgressAndKeepsEveryBufferedPage() async throws {
        try await isolated { terminal, _ in
            let command = "printf ready; /bin/sleep 0.25; printf '%032768d' 0; /bin/sleep 0.65; printf end; exit 13"
            let started = ContinuousClock.now
            async let complete = terminal.start(command: command, directory: nil, columns: 80, rows: 24,
                                                waitSeconds: 45, waitForExit: true)
            let early = try await terminal.start(command: command, directory: nil, columns: 80, rows: 24, waitSeconds: 45)
            try #require(early.running && early.text == "ready")
            try await Task.sleep(for: .milliseconds(450))
            let progress = try await terminal.scrollback(id: early.id, offset: nil)
            try #require(progress.endOffset > 6_000)
            let resumed = try await terminal.read(id: early.id, waitSeconds: 45, waitForExit: true)
            let finished = try await complete
            #expect(started.duration(to: .now) < .seconds(5))
            for first in [resumed, finished] {
                try #require(first.exitCode == 13 && !first.running && first.truncated)
                let (text, code) = try await collect(terminal, first)
                let full = first.id == early.id ? early.text + text : text
                #expect(full == "ready" + String(repeating: "0", count: 32_768) + "end")
                #expect(code == 13)
            }
        }
    }

    @Test func waitingThroughPromptDoesNotInventExitOrSubmitInput() async throws {
        try await isolated { terminal, _ in
            for seconds: Int? in [nil, 0, -1] {
                await #expect(throws: TerminalAccessError.invalid) {
                    try await terminal.start(command: "printf ready", directory: nil, columns: 80, rows: 24,
                                             waitSeconds: seconds, waitForExit: true)
                }
            }
            #expect(await terminal.retainedIDs().isEmpty)
            let began = ContinuousClock.now
            let prompt = try await terminal.start(command: """
                stty -echo; printf ready; IFS= read -r word; printf '%s' "$word"; exit 9
                """, directory: nil, columns: 80, rows: 24, waitSeconds: 1, waitForExit: true)
            try #require(prompt.text == "ready" && prompt.running && prompt.exitCode == nil)
            #expect(began.duration(to: .now) >= .seconds(1))
            let silent = try await terminal.read(id: prompt.id, waitSeconds: 1, waitForExit: true)
            try #require(silent.running && silent.exitCode == nil && silent.text.isEmpty)
            let result = try await terminal.write(id: silent.id, input: "ok\n")
            let (text, code) = try await collect(terminal, result)
            #expect(text == "ok" && code == 9)
        }
    }

    @Test func smallCompletedSessionsDoNotEvictOneAnotherByCount() async throws {
        try await isolated { terminal, _ in
            var first: UUID?
            for _ in 0..<13 {
                let job = try await terminal.start(command: "printf sample")
                let (text, code) = try await collect(terminal, job)
                #expect(text == "sample" && code == 0)
                first = first ?? job.id
            }
            let id = try #require(first)
            let original = try await terminal.scrollback(id: id, offset: 0)
            #expect(original.text == "sample")
        }
    }

    @Test func readDeadlinePreservesTheSameProcessAndPendingInput() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: """
                stty -echo; printf '%s ready' $$; IFS= read -r line; printf '%s %s' $$ "$line"; exit 17
                """)
            let (ready, _) = try await collect(terminal, first, until: "ready")
            let pid = try #require(pid_t(ready.prefix(while: \.isNumber)))
            let partial = try await terminal.write(id: first.id, input: "left")
            try #require(partial.running && partial.text.isEmpty)
            for invalid in [Int.min, -1, Int.max] {
                await #expect(throws: TerminalAccessError.invalid) {
                    try await terminal.read(id: first.id, waitSeconds: invalid)
                }
            }
            let immediate = try await terminal.read(id: first.id, waitSeconds: 0)
            #expect(immediate.id == first.id && immediate.running && immediate.text.isEmpty)
            let begin = ContinuousClock.now
            let quiet = try await terminal.read(id: first.id, waitSeconds: 2)
            let elapsed = begin.duration(to: .now)
            #expect(elapsed >= .milliseconds(1990) && elapsed < .seconds(4))
            #expect(quiet.id == first.id && quiet.running && quiet.exitCode == nil)
            #expect(quiet.text.isEmpty && !quiet.truncated)
            let submitted = try await terminal.write(id: quiet.id, input: " right\n")
            let (text, code) = try await collect(terminal, submitted)
            #expect(text == "\(pid) left right")
            #expect(code == 17)
        }
    }

    @Test func longReadWakesForOutputThenDrainsBufferedPagesWithoutWaitingForExit() async throws {
        try await isolated { terminal, _ in
            let first = try await terminal.start(command: "sleep 0.75; printf '%013000d' 9; exec sleep 15")
            try #require(first.running && first.text.isEmpty)
            let begin = ContinuousClock.now
            var text = ""
            while text.utf8.count < 13_000 {
                let frame = try await terminal.read(id: first.id, waitSeconds: 123)
                try #require(frame.running && !frame.text.isEmpty)
                #expect(frame.text.utf8.count <= 6000)
                text += frame.text
            }
            #expect(begin.duration(to: .now) < .seconds(3))
            let intact = text == String(repeating: "0", count: 12_999) + "9"
            #expect(intact)
        }
    }

    @Test func silentExitAndSessionExpiryBothInterruptLongReads() async throws {
        try await isolated(timeout: .seconds(2)) { terminal, _ in
            let first = try await terminal.start(command: "sleep 0.85; exit 29")
            let second = try await terminal.start(command: "exec sleep 15")
            try #require(first.running && second.running)
            let begin = ContinuousClock.now
            async let natural = terminal.read(id: first.id, waitSeconds: 15)
            async let expired = terminal.read(id: second.id, waitSeconds: 30)
            let (a, b) = try await (natural, expired)
            #expect(a.text.isEmpty && a.exitCode == 29 && !a.running)
            #expect(b.text.isEmpty && b.exitCode == 124 && !b.running)
            #expect(begin.duration(to: .now) < .seconds(4))
        }
    }

    @Test(arguments: [false, true])
    func cancelStopAndRevokePendingReadsAreScopedToTheirOwners(_ waitForExit: Bool) async throws {
        try await isolated { terminal, root in
            let one = try await terminal.start(command: "printf '%s ready' $$; exec sleep 15")
            let two = try await terminal.start(command: "printf '%s ready' $$; exec sleep 15")
            let three = try await terminal.start(command: "printf '%s ready' $$; exec sleep 15")
            var children = [pid_t]()
            for job in [one, two, three] {
                let (text, _) = try await collect(terminal, job, until: "ready")
                children.append(try #require(pid_t(text.prefix(while: \.isNumber))))
            }
            let other = HostTerminal(directory: root)
            await #expect(throws: TerminalAccessError.missing) { try await other.read(id: one.id, waitSeconds: 3601) }
            await other.close()
            let cancelled = Task { try await terminal.read(id: one.id, waitSeconds: 9007199254740991, waitForExit: waitForExit) }
            let stopped = Task { try await terminal.read(id: two.id, waitSeconds: 3601, waitForExit: waitForExit) }
            let revoked = Task { try await terminal.read(id: three.id, waitSeconds: 3601, waitForExit: waitForExit) }
            try await Task.sleep(for: .milliseconds(100))
            await #expect(throws: TerminalAccessError.busy) { try await terminal.read(id: one.id) }
            let begin = ContinuousClock.now
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { try await cancelled.value }
            #expect(kill(children[1], 0) == 0 && kill(children[2], 0) == 0)
            _ = try await terminal.stop(id: two.id)
            let frame = try await stopped.value
            #expect(frame.exitCode == 128 + SIGKILL && !frame.running)
            #expect(kill(children[2], 0) == 0)
            await terminal.close()
            await #expect(throws: TerminalAccessError.closed) { try await revoked.value }
            await #expect(throws: TerminalAccessError.closed) { try await terminal.read(id: three.id, waitSeconds: 1) }
            #expect(begin.duration(to: .now) < .seconds(2))
            try await expectGone(children)
        }
    }
}
